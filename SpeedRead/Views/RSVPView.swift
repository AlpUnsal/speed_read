import SwiftUI

struct RSVPView: View {
    let text: String
    let documentId: UUID?
    let startIndex: Int
    let initialWPM: Double
    let isSampleText: Bool
    let onExit: () -> Void
    
    @StateObject private var viewModel = RSVPViewModel()
    @ObservedObject private var settings = SettingsManager.shared

    @State private var showControls = true
    @State private var showUI = true
    @State private var uiHideTimer: Timer? = nil
    @AppStorage("hasShownSpeedHint") private var hasShownSpeedHint = false
    @State private var showSpeedHint: Bool

    @AppStorage("hasShownContextPeekHint") private var hasShownContextPeekHint = false
    @State private var showContextPeekHint: Bool

    // Session reader mode: the document's override, falling back to the global
    // default. Tutorial docs are always RSVP (its gestures are RSVP-only).
    @State private var currentMode: ReaderMode

    // Word picker — the reading -> RSVP handoff state
    @State private var isWordPickerActive = false
    @State private var pickerSelectedWordIndex: Int? = nil
    /// True until the user toggles modes in this session: reading mode then
    /// restores the exact saved line (reopen), instead of the switch-style
    /// paragraph-at-top + highlight.
    @State private var restoreExactLineOnEntry = true
    /// A new book (never opened, still at word 0) opens its contents full
    /// height once loaded, so the reader picks where to start.
    @State private var opensContentsOnLoad: Bool
    @State private var chapterListDetent: PresentationDetent = .medium
    @State private var appearedAt = Date()
    /// Measured width of the top bar's trailing icon group.

    init(text: String, documentId: UUID?, startIndex: Int, initialWPM: Double, isSampleText: Bool = false, onExit: @escaping () -> Void) {
        self.text = text
        self.documentId = documentId
        self.startIndex = startIndex
        self.initialWPM = initialWPM
        self.isSampleText = isSampleText
        self.onExit = onExit
        // For sample text: hints start hidden and are triggered by specific words
        // For regular books: show hints immediately if not yet shown
        _showSpeedHint = State(initialValue: isSampleText ? false : !UserDefaults.standard.bool(forKey: "hasShownSpeedHint"))
        _showContextPeekHint = State(initialValue: isSampleText ? false : !UserDefaults.standard.bool(forKey: "hasShownContextPeekHint"))

        let documentMode = documentId.flatMap { id in
            LibraryManager.shared.documents.first(where: { $0.id == id })?.readerMode
        }
        _currentMode = State(initialValue: isSampleText ? .rsvp : (documentMode ?? SettingsManager.shared.readerMode))

        let document = documentId.flatMap { id in LibraryManager.shared.documents.first(where: { $0.id == id }) }
        _opensContentsOnLoad = State(initialValue: !isSampleText
            && document.map { !$0.hasBeenOpened && $0.currentWordIndex == 0 && startIndex == 0 } == true)
    }
    
    @State private var currentWPMDisplay: Double? = nil
    @State private var hideWPMTimer: Timer? = nil
    @State private var lastDragY: CGFloat? = nil

    // Gated first-run tutorial (inert unless attached in onAppear)
    @StateObject private var tutorial = TutorialController()
    @AppStorage("hasCompletedTutorial") private var hasCompletedTutorial = false

    // Context Peek state
    @State private var showContextPeek = false
    @State private var peekIndex: Int = 0
    @State private var peekBaseIndex: Int = 0
    @State private var originalPeekIndex: Int = 0
    @State private var peekDragOffset: CGFloat = 0
    // Whether peek was already open when the current peek-zone drag began —
    // the left-edge exit swipe must not fire mid-scroll-session
    @State private var peekZoneDragActive = false
    @State private var peekOpenAtDragStart = false
    // A peek-zone drag that starts at the left edge waits to see which way
    // it goes: sideways is the exit swipe, up or down opens peek.
    @State private var edgeDragIntent: EdgeDragIntent = .none

    // Swipe-to-exit: the reader follows the finger sideways and either
    // leaves to the right or springs back.
    @State private var exitDragOffset: CGFloat = 0
    /// Drag translation when the exit swipe took hold; nil when not swiping.
    @State private var exitDragOrigin: CGFloat? = nil
    @State private var resumeAfterExitDrag = false
    // True while each drag that can move the reader is live. Unlike
    // onEnded, these reset even when the system cancels the touch
    // (app backgrounded, Control Center, an alert), so a swipe cut off
    // mid-way can't leave the reader stuck half off screen.
    @GestureState private var peekZoneGestureLive = false
    @GestureState private var exitSwipeGestureLive = false
    @State private var wasPlayingBeforePeek = false

    // Double-tap tracking (manual, to avoid SwiftUI's single-tap delay)
    @State private var lastRightTapTime: Date = .distantPast
    @State private var lastLeftTapTime: Date = .distantPast
    /// The skip mark on screen, if any, and the timer that takes it away.
    @State private var skipFlash: SkipFlash? = nil
    @State private var skipFlashHide: DispatchWorkItem? = nil

    // Navigation & Search state
    @State private var showSearch = false
    @State private var showChapterList = false
    @State private var showSettings = false
    
    // Scrubbing state
    @State private var isScrubbing = false
    @State private var scrubProgress: Double = 0
    @State private var scrubIndex: Int = 0
    @State private var wasPlayingBeforeScrub = false
    @State private var preScrubIndex: Int? = nil
    @State private var showReturnPrompt = false
    @State private var pillJumpDestinationIndex: Int? = nil
    
    // View lifecycle guard — prevents late-firing async callbacks from
    // overwriting progress after the user has already exited the reader
    @State private var isViewActive = false
    
    // Figure viewer state
    @State private var showFigureViewer = false
    @State private var showFigureExpanded = false
    @State private var figureImage: UIImage? = nil
    @State private var figureZoomScale: CGFloat = 1.0
    @State private var figureLastZoomScale: CGFloat = 1.0
    @State private var figurePanOffset: CGSize = .zero
    @State private var figureLastPanOffset: CGSize = .zero
    
    // Dictionary State
    @State private var wordToDefine: DefinedWord? = nil
    
    var body: some View {
        GeometryReader { mainGeo in
            let isLandscape = mainGeo.size.width > mainGeo.size.height
            let landscapeScale = isLandscape ? 1.5 : 1.0
            
            ZStack {
                // Background
                settings.backgroundColor
                    .ignoresSafeArea()
                    .onTapGesture {
                        if currentMode == .reading {
                            toggleReadingUI()
                        } else {
                            handlePlayPause()
                        }
                    }

                // Reader Content
                    if currentMode == .reading {
                        NormalReadingView(
                            viewModel: viewModel,
                            settings: settings,
                            onTap: { toggleReadingUI() },
                            onWordLongPress: { word in
                                viewModel.pause()
                                let cleanWord = word.cleanForDictionary()
                                if !cleanWord.isEmpty {
                                    wordToDefine = DefinedWord(term: cleanWord)
                                }
                            },
                            isWordPickerActive: isWordPickerActive,
                            pickerSelectedWordIndex: pickerSelectedWordIndex,
                            onWordPicked: { globalIndex in
                                handleWordPicked(globalIndex)
                            },
                            restoresExactLine: restoreExactLineOnEntry
                        )
                        .ignoresSafeArea()
                    } else {
                    // Word Display (centered with ORP anchor)
                    // A scene break shows its mark instead of the symbols
                    // (the focus lines stay, framing it).
                    let shownWord = viewModel.sceneBreakID == nil ? viewModel.currentWord : ""
                    let wordSize = WordDisplayView.fontSize(for: shownWord) * settings.fontSizeMultiplier * landscapeScale
                    WordDisplayView(
                        word: shownWord,
                        fontSize: wordSize,
                        fontName: settings.fontName,
                        theme: settings.theme
                    )
                    .overlay {
                        // The mark runs its own entrance and exit, timed to
                        // the hold, so it comes and goes with no transition:
                        // the word before is already gone when it appears,
                        // and it has faded itself out before the next word.
                        if let breakID = viewModel.sceneBreakID {
                            SceneBreakMark(fontSize: wordSize,
                                           highlight: WordDisplayView.highlightColor(for: settings.theme),
                                           text: WordDisplayView.textColor(for: settings.theme),
                                           duration: viewModel.sceneBreakSeconds,
                                           isPlaying: viewModel.isPlaying)
                                .id(breakID)
                                .transition(.identity)
                        }
                    }
                    .contentShape(Rectangle())
                    // Fades out for the title card; the next chapter's first
                    // word comes back (a near-snap, like any word) only once
                    // the card has fully gone.
                    // Scoped to opacity alone, so the word itself never
                    // crossfades from the old chapter's last word.
                    .animation(viewModel.chapterBreak == nil
                               ? .easeOut(duration: ChapterBreak.wordRevealDuration)
                                    .delay(ChapterBreak.wordRevealDelay)
                               : .easeOut(duration: ChapterBreak.wordHideDuration)) {
                        $0.opacity(viewModel.chapterBreak == nil ? 1 : 0)
                    }
                    .offset(y: (showFigureViewer && !showFigureExpanded) ? mainGeo.size.height * 0.15 : 0)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: showFigureViewer)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: showFigureExpanded)
                    .onLongPressGesture(minimumDuration: 0.25) {
                        viewModel.pause()
                        tutorial.reportLongPressStarted()
                        let cleanWord = viewModel.currentWord.cleanForDictionary()
                        if !cleanWord.isEmpty {
                            wordToDefine = DefinedWord(term: cleanWord)
                        }
                        let impact = UIImpactFeedbackGenerator(style: .medium)
                        impact.impactOccurred()
                    }
                    .onTapGesture {
                        handlePlayPause()
                    }

                    // Between chapters: the next chapter's title, in the
                    // middle band between the top bar and the controls.
                    // The container carries the fade-out: a removal animation
                    // attached to the transition alone doesn't run here.
                    ZStack {
                        if let chapterBreak = viewModel.chapterBreak {
                            ChapterBreakCard(chapterBreak: chapterBreak,
                                             nameSize: (isLandscape ? 30 : 34) * min(1.3, max(0.85, settings.fontSizeMultiplier)))
                                .frame(width: min(mainGeo.size.width - 72, 560),
                                       height: mainGeo.size.height * (isLandscape ? 0.56 : 0.5))
                                .position(x: mainGeo.size.width / 2, y: mainGeo.size.height / 2)
                                .contentShape(Rectangle())
                                .onTapGesture { handlePlayPause() }
                                .id(chapterBreak.startIndex)
                                // In only once the last word has fully gone; out
                                // before the first word starts, so they never overlap.
                                .transition(.asymmetric(
                                    insertion: .opacity.animation(
                                        .easeInOut(duration: ChapterBreak.cardRevealDuration)
                                            .delay(ChapterBreak.cardRevealDelay)),
                                    removal: .opacity))
                        }
                    }
                    .animation(.easeInOut(duration: ChapterBreak.cardFadeOut),
                               value: viewModel.chapterBreak?.startIndex)

                    // Dialogue indicator bar (right side)
                    if settings.showDialogueIndicator {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(settings.accentColor.opacity(viewModel.isInsideDialogue ? 0.35 : 0))
                            .frame(width: 2.5, height: 30)
                            .position(x: mainGeo.size.width * 0.85, y: mainGeo.size.height / 2)
                            .offset(y: (showFigureViewer && !showFigureExpanded) ? mainGeo.size.height * 0.15 : 0)
                            .animation(.easeInOut(duration: 0.15), value: viewModel.isInsideDialogue)
                            .allowsHitTesting(false)
                    }

                    // 10-second skip: a soft glow blooming from where the
                    // reader tapped (or that side, for the buttons). It runs
                    // its own entrance, repeats and exit; the fade only covers
                    // a run cut short by a skip the other way. Spans the whole
                    // screen.
                    ZStack {
                        if let flash = skipFlash {
                            SkipIndicator(flash: flash,
                                          shade: settings.textColor,
                                          ink: settings.secondaryTextColor,
                                          isDark: settings.theme.colorScheme == .dark,
                                          fontName: settings.fontName,
                                          lineY: mainGeo.size.height / 2
                                            + ((showFigureViewer && !showFigureExpanded) ? mainGeo.size.height * 0.15 : 0),
                                          lineFontSize: 48 * settings.fontSizeMultiplier * landscapeScale,
                                          safeArea: mainGeo.safeAreaInsets)
                                .id(flash.id)
                                .transition(.asymmetric(insertion: .identity, removal: .opacity))
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: skipFlash?.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }
                
                // UI Overlay
                VStack {
                    // Top bar with exit button, restart, and progress
                    // In paragraph mode: always visible
                    // In RSVP mode: fades when playing
                    // [X]   progress   [•••]  — one round button on each side
                    // keeps the progress truly centered with room to be large;
                    // mode switch, Settings and Start Over live in the menu.
                    ZStack {
                        Group {
                            if tutorial.isActive && tutorial.currentStep != .finished {
                                Text("\(tutorial.currentStepNumber) of \(TutorialController.totalSteps)")
                            } else {
                                ViewThatFits(in: .horizontal) {
                                    Text("Chapter \(viewModel.chapterProgressPercentage)% · Book \(viewModel.bookProgressPercentage)%")
                                    Text("Ch. \(viewModel.chapterProgressPercentage)% · \(viewModel.bookProgressPercentage)%")
                                    Text("\(viewModel.bookProgressPercentage)%")
                                }
                            }
                        }
                        .font(.custom("EBGaramond-Regular", size: 20))
                        .foregroundColor(chromeIconColor)
                        .lineLimit(1)
                        // Clear of the round button on each side (plus Skip during the tutorial).
                        .padding(.horizontal, chromeEdgeInset + 44 + 8 + (tutorial.isActive ? 64 : 0))

                        HStack(spacing: 8) {
                            Button(action: { saveProgressAndExit() }) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 20, weight: .light))
                                    .foregroundColor(chromeIconColor)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                            }
                            .glassBackground(in: Circle(), interactive: true, legacyMaterial: false)
                            .padding(.leading, chromeEdgeInset)

                            Spacer()

                            // Quiet tutorial escape hatch — the doc stays in the library
                            if tutorial.isActive {
                                Button(action: {
                                    hasCompletedTutorial = true
                                    tutorial.deactivate()
                                    saveProgressAndExit()
                                }) {
                                    Text("Skip")
                                        .font(.custom("EBGaramond-Regular", size: 16))
                                        .foregroundColor(chromeIconColor)
                                        .padding(.horizontal, 14)
                                        .frame(height: 44)
                                }
                                .glassBackground(in: Capsule(), interactive: true, legacyMaterial: false)
                            }

                            Menu {
                                // Reader mode switch (hidden for the tutorial — its
                                // gesture teaching is RSVP-only)
                                if !isSampleText {
                                    Button(action: { toggleMode() }) {
                                        Label(currentMode == .reading ? "Speed Reading" : "Normal Reading",
                                              systemImage: currentMode == .reading ? "text.word.spacing" : "text.alignleft")
                                    }
                                }

                                Button(action: {
                                    viewModel.pause()
                                    uiHideTimer?.invalidate()
                                    withAnimation { showUI = true }
                                    showSettings = true
                                }) {
                                    Label("Settings", systemImage: "gearshape")
                                }

                                Button(action: {
                                    let currentIndex = viewModel.currentIndex
                                    viewModel.reset()
                                    if currentIndex > 100 {
                                        preScrubIndex = currentIndex
                                        pillJumpDestinationIndex = viewModel.currentIndex
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                                            showReturnPrompt = true
                                        }
                                    }
                                }) {
                                    Label("Start Over", systemImage: "arrow.counterclockwise")
                                }
                                // Menu content appears/disappears with the menu: keep
                                // the chrome from auto-hiding under an open menu.
                                .onAppear { holdChromeForMenu() }
                                .onDisappear { releaseChromeAfterMenu() }
                            } label: {
                                // Glass on the label: an interactive glass effect
                                // on the Menu itself swallows the tap that opens it.
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 20, weight: .light))
                                    .foregroundColor(chromeIconColor)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                                    .glassBackground(in: Circle(), legacyMaterial: false)
                            }
                            .accessibilityLabel("More")
                            .padding(.trailing, chromeEdgeInset)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .frame(maxWidth: .infinity)
                    .background { topBarBackground }
                    .opacity(showUI ? 1.0 : 0.0)
                    .animation(.easeOut(duration: 0.5), value: showUI)
                    .allowsHitTesting(showUI)
                    
                    Spacer()
                    
                    // Bottom controls - [Sections] [◀10] [Play/Pause] [10▶] [Search]
                    // Only show in RSVP mode (not reading mode)
                    if currentMode != .reading {
                        HStack(spacing: chromeBottomSpacing) {
                            // Sections button (opens chapter/heading list)
                            sectionsButton(size: 44)
                            
                            // Skip backward 10 seconds
                            Button(action: {
                                let skipCount = Int((viewModel.wordsPerMinute / 60.0) * 10.0)
                                if showContextPeek {
                                    jumpToWordAndDismiss(max(0, peekIndex - max(1, skipCount)))
                                } else {
                                    viewModel.skipBackward(by: max(1, skipCount))
                                }
                                showSkip(.backward)
                            }) {
                                Image(systemName: "gobackward.10")
                                .font(.system(size: 20, weight: .light))
                                .foregroundColor(chromeIconColor)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(ScaleButtonStyle())
                            
                            // Play/Pause
                            Button(action: {
                                if showContextPeek {
                                    hideContextPeek()
                                }
                                handlePlayPause()
                            }) {
                                Image(systemName: viewModel.isPlaying ? "pause" : "play.fill")
                                    .font(.system(size: 24, weight: .light))
                                    .foregroundColor(chromeIconColor)
                                    .frame(width: 60, height: 60)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(ScaleButtonStyle())
                            
                            // Skip forward 10 seconds
                            Button(action: {
                                let skipCount = Int((viewModel.wordsPerMinute / 60.0) * 10.0)
                                if showContextPeek {
                                    jumpToWordAndDismiss(min(viewModel.totalWords - 1, peekIndex + max(1, skipCount)))
                                } else {
                                    viewModel.skipForward(by: max(1, skipCount))
                                }
                                showSkip(.forward)
                            }) {
                                Image(systemName: "goforward.10")
                                    .font(.system(size: 20, weight: .light))
                                    .foregroundColor(chromeIconColor)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(ScaleButtonStyle())
                            
                            // Search button
                            searchButton(size: 44)

                        }
                        .padding(.horizontal, chromeGroupPadding * 4)
                        .glassBackground(in: Capsule(), legacyMaterial: false)
                        .padding(.bottom, 20)
                        .opacity(showUI ? 1.0 : 0.0)
                        .animation(.easeOut(duration: 0.5), value: showUI)
                        .allowsHitTesting(showUI)
                    } else {
                        // Controls for reading mode - [Sections] [Search]
                        HStack(spacing: chromeReadingSpacing) {
                            // Sections button
                            sectionsButton(size: 50)
                            
                            // Search button
                            searchButton(size: 50)
                        }
                        .modifier(ReadingBottomBarBackground(color: settings.backgroundColor))
                        .frame(maxWidth: .infinity)
                        .background { bottomBarBackground }
                        .opacity(showUI ? 1.0 : 0.0)
                        .animation(.easeOut(duration: 0.5), value: showUI)
                        .allowsHitTesting(showUI)
                    }
                }
                .zIndex(10) // Ensure buttons are above reader content
                
                // Speed control zone & Feedback Overlay
                GeometryReader { geo in
                    // Swipe zone covers right third of screen, full height (Speed Reader Mode only)
                    if currentMode != .reading {
                        let isFigureVisible = showFigureViewer && !showFigureExpanded
                        let zoneHeight = isFigureVisible ? geo.size.height * 0.5 : geo.size.height
                        let zoneY = isFigureVisible ? geo.size.height * 0.75 : geo.size.height * 0.5
                        
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .frame(width: geo.size.width * 0.33, height: zoneHeight)
                            .position(x: geo.size.width * 0.835, y: zoneY)
                            .gesture(
                            DragGesture(minimumDistance: 20, coordinateSpace: .local)
                                .onChanged { value in
                                    // Track incremental Y movement for accurate direction detection
                                    if lastDragY == nil {
                                        lastDragY = value.location.y
                                    }
                                    let deltaY = value.location.y - (lastDragY ?? value.location.y)
                                    lastDragY = value.location.y
                                    
                                    // Swipe up (negative deltaY) = faster, swipe down = slower
                                    let sensitivity: Double = 1.5
                                    let wpmDelta = -deltaY * sensitivity
                                    let newWPM = viewModel.wordsPerMinute + wpmDelta
                                    viewModel.wordsPerMinute = min(max(newWPM, viewModel.minWPM), viewModel.maxWPM)
                                    
                                    // Show WPM feedback
                                    currentWPMDisplay = viewModel.wordsPerMinute
                                    hideWPMTimer?.invalidate()

                                    tutorial.reportSpeedGestureActive()

                                    // Hide the initial hint after first use
                                    if showSpeedHint {
                                        hasShownSpeedHint = true
                                        withAnimation(.easeOut(duration: 0.3)) {
                                            showSpeedHint = false
                                        }
                                    }
                                }
                                .onEnded { _ in
                                    lastDragY = nil
                                    // Hide WPM display after a delay
                                    hideWPMTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { _ in
                                        withAnimation(.easeOut(duration: 0.3)) {
                                            currentWPMDisplay = nil
                                        }
                                    }
                                }
                        )
                        .onTapGesture(coordinateSpace: .global) { location in
                            let now = Date()
                            let elapsed = now.timeIntervalSince(lastRightTapTime)
                            lastRightTapTime = now

                            if elapsed < 0.3 {
                                // Double-tap: undo the play/pause from first tap, then skip
                                handlePlayPause()
                                let wasPlaying = viewModel.isPlaying
                                viewModel.skipForward(seconds: 10)
                                if wasPlaying { viewModel.play() }
                                showSkip(.forward, at: location)
                                let impact = UIImpactFeedbackGenerator(style: .medium)
                                impact.impactOccurred()
                                lastRightTapTime = .distantPast
                            } else {
                                // Single tap: immediate play/pause
                                handlePlayPause()
                            }
                        }
                    } // End if not paragraph mode (gesture zone)
                    
                    // WPM feedback display (shows during/after swipe)
                    if let wpm = currentWPMDisplay {
                        let isFigureVisible = showFigureViewer && !showFigureExpanded
                        Text("\(Int(wpm)) WPM")
                            .font(.custom("EBGaramond-Regular", size: 18))
                            .foregroundColor(Color(hex: "888888"))
                            .position(x: geo.size.width * 0.85, y: isFigureVisible ? geo.size.height * 0.60 : geo.size.height * 0.45)
                            .transition(.opacity)
                    }
                    
                    // Initial hint (fades away after first swipe)
                    if showSpeedHint && currentMode != .reading {
                        let isFigureVisible = showFigureViewer && !showFigureExpanded
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.up.and.down")
                            .font(.system(size: 24))
                            Text("Swipe to\nadjust speed")
                            .font(.custom("EBGaramond-Regular", size: 14))
                            .multilineTextAlignment(.center)
                        }
                        .foregroundColor(Color(hex: "555555"))
                        .position(x: geo.size.width * 0.85, y: isFigureVisible ? geo.size.height * 0.70 : geo.size.height * 0.55)
                        .transition(.opacity)
                    }
                    
                    // Context Peek Hint (Left side)
                    if showContextPeekHint && currentMode != .reading {
                        let isFigureVisible = showFigureViewer && !showFigureExpanded
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.up.and.down")
                            .font(.system(size: 24))
                            Text("Swipe to\nscroll")
                            .font(.custom("EBGaramond-Regular", size: 14))
                            .multilineTextAlignment(.center)
                        }
                        .foregroundColor(Color(hex: "555555"))
                        .position(x: geo.size.width * 0.15, y: isFigureVisible ? geo.size.height * 0.70 : geo.size.height * 0.55)
                        .transition(.opacity)
                    }

                    // Tutorial checkpoint hint — stays until the gesture is performed
                    if let hint = tutorial.activeHint {
                        TutorialHintOverlay(icon: hint.hintIcon, text: hint.hintText)
                            .position(tutorialHintPoint(for: hint.hintPosition, in: geo))
                    }

                    // Grace-period beat before the stream restarts
                    if tutorial.isGracePeriod {
                        Text("Resuming…")
                            .font(.custom("EBGaramond-Regular", size: 14))
                            .foregroundColor(settings.mutedTextColor)
                            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.62)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                } // End GeometryReader
                
                // Context Peek zone - only in speed reader mode
                if currentMode != .reading {
                    GeometryReader { geo in
                        let isFigureVisible = showFigureViewer && !showFigureExpanded
                        let peekZoneHeight = isFigureVisible ? geo.size.height * 0.5 : geo.size.height * 0.7
                        let peekZoneY = isFigureVisible ? geo.size.height * 0.75 : geo.size.height * 0.5
                        
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .frame(width: geo.size.width * 0.35, height: peekZoneHeight)
                            .position(x: geo.size.width * 0.15, y: peekZoneY)
                            .gesture(
                                DragGesture(coordinateSpace: .global)
                                    .updating($peekZoneGestureLive) { _, live, _ in live = true }
                                    .onChanged { value in
                                        if !peekZoneDragActive {
                                            peekZoneDragActive = true
                                            peekOpenAtDragStart = showContextPeek
                                            // Never mid-peek-session, where a scroll drag
                                            // drifting right must not exit the reader
                                            edgeDragIntent = !showContextPeek && value.startLocation.x < 40
                                                ? .undecided : .none
                                        }

                                        // Left-edge swipe-to-exit: decide once the drag has a direction.
                                        if edgeDragIntent == .undecided {
                                            let dx = value.translation.width, dy = value.translation.height
                                            if dx > 12 && dx > abs(dy) * 1.5 {
                                                edgeDragIntent = .exit
                                            } else if abs(dy) > 12 || dx < -12 {
                                                edgeDragIntent = .none
                                            } else {
                                                return
                                            }
                                        }
                                        if edgeDragIntent == .exit {
                                            trackExitDrag(value)
                                            return
                                        }

                                        // Show context peek on first drag
                                        if !showContextPeek {
                                            // Dismiss hint if visible
                                            if showContextPeekHint {
                                                hasShownContextPeekHint = true
                                                withAnimation(.easeOut(duration: 0.3)) {
                                                    showContextPeekHint = false
                                                }
                                            }

                                            withAnimation(.easeOut(duration: 0.2)) {
                                                showContextPeek = true
                                            }
                                            peekIndex = viewModel.currentIndex
                                            peekBaseIndex = viewModel.currentIndex
                                            originalPeekIndex = viewModel.currentIndex
                                            // Pause if playing
                                            if viewModel.isPlaying {
                                                wasPlayingBeforePeek = true
                                                viewModel.togglePlayPause()
                                            }
                                        }
                                        
                                        scrollPeek(translation: value.translation.height)
                                    }
                                    .onEnded { value in
                                        peekZoneDragActive = false
                                        if edgeDragIntent == .exit {
                                            edgeDragIntent = .none
                                            endExitDrag(value, screenWidth: geo.size.width)
                                            return
                                        }
                                        edgeDragIntent = .none
                                        settlePeek()
                                    }
                            )
                            .onTapGesture(coordinateSpace: .global) { location in
                                let now = Date()
                                let elapsed = now.timeIntervalSince(lastLeftTapTime)
                                lastLeftTapTime = now

                                if elapsed < 0.3 {
                                    // Double-tap: undo the play/pause from first tap, then skip
                                    handlePlayPause()
                                    let wasPlaying = viewModel.isPlaying
                                    viewModel.skipBackward(seconds: 10)
                                    if wasPlaying { viewModel.play() }
                                    showSkip(.backward, at: location)
                                    let impact = UIImpactFeedbackGenerator(style: .medium)
                                    impact.impactOccurred()
                                    lastLeftTapTime = .distantPast
                                } else {
                                    // Single tap: immediate play/pause
                                    handlePlayPause()
                                }
                            }
                    }
                }
                
                // Context Peek Overlay
                if showContextPeek {
                    ZStack {
                        // Semi-transparent background
                        settings.backgroundColor
                            .opacity(0.95)
                            .ignoresSafeArea()
                        
                        // Word list centered on peekIndex - tap word to jump.
                        // Laid out from the centre word outward, so chapter
                        // dividers never move the word under the centre line.
                        let peekLayout = PeekWheelLayout(
                            center: peekIndex, total: viewModel.totalWords,
                            halfCount: isLandscape ? 3 : 7,
                            pitch: Self.peekRowPitch, dividerSpace: Self.peekDividerSpace,
                            chapterStarts: viewModel.chapterBreakStarts)
                        let peekReach = CGFloat(isLandscape ? 3 : 7) * Self.peekRowPitch
                        ZStack {
                            ForEach(peekLayout.dividers) { divider in
                                let chapter = viewModel.chapterBreaks[divider.start]
                                PeekChapterDivider(
                                    title: chapter?.label ?? chapter?.name ?? "",
                                    isLabel: chapter?.label != nil,
                                    fontName: settings.fontName,
                                    color: settings.secondaryTextColor,
                                    strength: 1 - 0.55 * Double(abs(divider.y) / peekReach))
                                    .offset(y: divider.y)
                            }
                            ForEach(peekLayout.rows) { row in
                                let offset = row.offset
                                let wordIndex = peekIndex + offset
                                HStack(spacing: 40) {
                                    // Horizontal line for current position (left side)
                                    if offset == 0 {
                                        Rectangle()
                                            .fill(settings.textColor.opacity(0.3))
                                            .frame(width: 40, height: 1)
                                    } else {
                                        Spacer().frame(width: 40)
                                    }
                                    
                                    // Build word with ORP highlighting
                                    // Build word row with geometry for fixed lines
                                    GeometryReader { geo in
                                        ZStack {
                                            // The word itself
                                            HStack(spacing: 0) {
                                                ForEach(Array(viewModel.word(at: wordIndex).enumerated()), id: \.offset) { charIndex, character in
                                                    let word = viewModel.word(at: wordIndex)
                                                    let orpIndex = FontMetricsCache.orpIndex(for: word)
                                                    let isORP = (offset == 0 && charIndex == orpIndex)
                                                    let fontSize = (offset == 0 ? 40 : 20) * settings.fontSizeMultiplier
                                                    
                                                    Text(String(character))
                                                        .font(ReaderFonts.font(name: settings.fontName, size: fontSize))
                                                        .foregroundColor(
                                                            isORP
                                                                ? settings.accentColor // Red for ORP letter
                                                                : (offset == 0 
                                                                    ? settings.textColor 
                                                                    : settings.textColor.opacity(0.4 - Double(abs(offset)) * 0.04))
                                                        )
                                                        .fontWeight(.regular)
                                                }
                                            }
                                            .fixedSize(horizontal: true, vertical: false)
                                            .offset(x: offset == 0 ? calculateORPOffset(for: viewModel.word(at: wordIndex), in: geo) : 0)
                                            .position(x: geo.size.width / 2, y: geo.size.height / 2)
                                            

                                        }
                                    }
                                    .frame(height: 40)
                                    
                                    // Horizontal line for current position (right side)
                                    if offset == 0 {
                                        Rectangle()
                                            .fill(settings.textColor.opacity(0.3))
                                            .frame(width: 40, height: 1)
                                    } else {
                                        Spacer().frame(width: 40)
                                    }
                                }
                                .onTapGesture {
                                    jumpToWordAndDismiss(wordIndex)
                                }
                                .offset(y: row.y)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(y: peekColumnOffset + ((showFigureViewer && !showFigureExpanded) ? UIScreen.main.bounds.height * 0.15 : 0))
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                scrollPeek(translation: value.translation.height)
                            }
                            .onEnded { _ in
                                settlePeek()
                            }
                    )
                    .onTapGesture {
                        hideContextPeek()
                    }
                    .transition(.opacity)
                }
                
                // Scrubbing Preview Bubble
                if isScrubbing {
                    VStack(spacing: 4) {
                        Text(viewModel.word(at: scrubIndex))
                            .font(ReaderFonts.font(name: settings.fontName, size: 28))
                            .foregroundColor(settings.textColor)
                        
                        Text("\(scrubIndex + 1) / \(viewModel.totalWords)")
                            .font(.custom("EBGaramond-Regular", size: 14))
                            .foregroundColor(settings.secondaryTextColor)
                        
                        if let section = viewModel.currentSectionLabel(at: scrubIndex) {
                            Text(section)
                                .font(.custom("EBGaramond-Regular", size: 12))
                                .foregroundColor(settings.mutedTextColor)
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 20)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(settings.backgroundColor)
                            .shadow(color: Color.black.opacity(0.1), radius: 10, x: 0, y: 4)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(settings.cardBorderColor, lineWidth: 0.5)
                    )
                    .position(x: UIScreen.main.bounds.width / 2, y: UIScreen.main.bounds.height - 120)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .zIndex(100)
                }

                // Progress bar at bottom
                VStack(spacing: 0) {
                    Spacer()

                    GeometryReader { geometry in
                        ZStack(alignment: .bottom) {
                            // Visual Bar (remains thin and sleek)
                            ZStack(alignment: .leading) {
                                Rectangle()
                                    .fill(settings.progressBarBackgroundColor)
                                    .frame(height: 3)

                                Rectangle()
                                    .fill(settings.accentColor)
                                    .frame(width: geometry.size.width * (isScrubbing ? scrubProgress : viewModel.progress), height: 3)
                            }
                            .frame(height: 3)

                            // Interaction Zone (Invisible, larger touch target)
                            // 20pt keeps the zone below the bottom control buttons
                            Color.clear
                                .frame(height: 20)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { value in
                                            if !isScrubbing {
                                                if abs(value.translation.width) < 10 && abs(value.translation.height) < 10 {
                                                    return
                                                }
                                                if abs(value.translation.height) > abs(value.translation.width) * 1.2 {
                                                    return
                                                }
                                                isScrubbing = true
                                                wasPlayingBeforeScrub = viewModel.isPlaying
                                                preScrubIndex = viewModel.currentIndex
                                                // The drag mutates currentIndex via updateIndexOnly,
                                                // so hand goToIndex the true departure point now
                                                viewModel.markDepartureForNextJump(viewModel.currentIndex)
                                                viewModel.pause()
                                                let generator = UIImpactFeedbackGenerator(style: .light)
                                                generator.impactOccurred()
                                            }

                                            let progress = min(max(value.location.x / geometry.size.width, 0), 1)
                                            scrubProgress = progress
                                            let newIndex = Int(progress * Double(viewModel.totalWords - 1))
                                            scrubIndex = newIndex
                                            viewModel.updateIndexOnly(newIndex)
                                        }
                                        .onEnded { _ in
                                            if isScrubbing {
                                                isScrubbing = false
                                                viewModel.goToIndex(scrubIndex)

                                                if let prevIndex = preScrubIndex, abs(scrubIndex - prevIndex) > 100 {
                                                    pillJumpDestinationIndex = scrubIndex
                                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                                                        showReturnPrompt = true
                                                    }
                                                } else {
                                                    showReturnPrompt = false
                                                }

                                                let generator = UIImpactFeedbackGenerator(style: .medium)
                                                generator.impactOccurred()
                                            }
                                        }
                                )
                        }
                        .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                    .frame(height: 20)
                    .padding(.bottom, 0)
                }
                .padding(.bottom, 8)
                .ignoresSafeArea(.all, edges: [.horizontal])
                .zIndex(10)
                .opacity(showUI ? 1.0 : 0.0)
                .animation(.easeOut(duration: 0.5), value: showUI)
                .allowsHitTesting(showUI)

                // Return Prompt Overlay
                if showReturnPrompt {
                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            Button(action: {
                                if let idx = preScrubIndex {
                                    viewModel.goToIndex(idx)
                                    preScrubIndex = nil
                                    pillJumpDestinationIndex = nil
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        showReturnPrompt = false
                                    }
                                }
                            }) {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.uturn.backward")
                                        .font(.system(size: 14, weight: .light))
                                    Text("Return to position")
                                        .font(.custom("EBGaramond-Regular", size: 16))
                                }
                                .foregroundColor(settings.textColor)
                            }

                            Button(action: {
                                preScrubIndex = nil
                                pillJumpDestinationIndex = nil
                                withAnimation(.easeOut(duration: 0.2)) {
                                    showReturnPrompt = false
                                }
                            }) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .light))
                                    .foregroundColor(settings.textColor.opacity(0.5))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(settings.backgroundColor)
                                .shadow(color: Color.black.opacity(0.15), radius: 8, x: 0, y: 4)
                        )
                        .overlay(
                            Capsule()
                                .stroke(settings.cardBorderColor, lineWidth: 0.5)
                        )
                        .padding(.bottom, 80) // Position above the progress bar and buttons
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    .zIndex(100)
                }

                // Word Picker Banner (reading -> RSVP handoff)
                if isWordPickerActive {
                    VStack {
                        Spacer()
                        HStack(spacing: 12) {
                            Text("Tap a word to start there")
                                .font(.custom("EBGaramond-Regular", size: 16))
                                .foregroundColor(settings.textColor)

                            Button(action: { confirmWordPickerSelection() }) {
                                HStack(spacing: 6) {
                                    Text("Start here")
                                        .font(.custom("EBGaramond-Regular", size: 16))
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 10, weight: .light))
                                }
                                .foregroundColor(settings.accentColor)
                            }

                            Button(action: { cancelWordPicker() }) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .light))
                                    .foregroundColor(settings.textColor.opacity(0.5))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(settings.backgroundColor)
                                .shadow(color: Color.black.opacity(0.15), radius: 8, x: 0, y: 4)
                        )
                        .overlay(
                            Capsule()
                                .stroke(settings.cardBorderColor, lineWidth: 0.5)
                        )
                        .padding(.bottom, 80)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    .zIndex(100)
                }
            // --- FIGURE OVERLAYS (extracted to fix type-check timeout) ---
            figureHalfScreenOverlay(geo: mainGeo)
            figureExpandedOverlay()

            // Tutorial finale — "you just read at N WPM" payoff card
            if tutorial.showStatCard {
                TutorialStatCardView(wpm: tutorial.finalWPMAchieved) {
                    hasCompletedTutorial = true
                    // The tutorial already taught both gestures — skip the
                    // first-book coach marks for speed and peek
                    hasShownSpeedHint = true
                    hasShownContextPeekHint = true
                    tutorial.deactivate()
                    saveProgressAndExit()
                }
                .zIndex(300)
            }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20, coordinateSpace: .global)
                    .updating($exitSwipeGestureLive) { _, live, _ in live = true }
                    .onChanged { value in
                        // Once the exit swipe has hold, it follows the finger
                        // both ways until release.
                        if exitDragOrigin != nil {
                            trackExitDrag(value)
                            return
                        }
                        guard !showFigureViewer,
                              !showFigureExpanded,
                              !isScrubbing,
                              !showContextPeek,
                              edgeDragIntent == .none,
                              value.startLocation.y < mainGeo.size.height - 80,
                              value.translation.width > 24,
                              value.translation.width > abs(value.translation.height) * 2.0 else {
                            return
                        }
                        trackExitDrag(value)
                    }
                    .onEnded { value in
                        endExitDrag(value, screenWidth: mainGeo.size.width)
                    }
            )
            .sheet(item: $wordToDefine, onDismiss: {
                tutorial.reportDictionarySheetDismissed()
            }) { definedWord in
                DictionaryView(term: definedWord.term)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                // Leaving the app mid-swipe: settle the reader back open.
                settleInterruptedExitDrag(resume: false)
                viewModel.pause()
                uiHideTimer?.invalidate()
                withAnimation { showUI = true }
                
                // Force an immediate synchronous save when backgrounding
                saveProgress()
                LibraryManager.shared.forceSave()
            }
            .onChange(of: viewModel.figureToShow) { _, figure in
                guard let figure = figure else { return }
                // Already paused by ViewModel — just load image and show overlay
                if isSampleText {
                    figureImage = UIImage(named: figure.imageFileName)
                } else if let docId = documentId {
                    figureImage = LibraryManager.shared.loadFigureImage(for: docId, fileName: figure.imageFileName)
                }
                uiHideTimer?.invalidate()
                withAnimation { showUI = true }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    showFigureViewer = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                // Redundancy: force save again if needed
                saveProgress()
                LibraryManager.shared.forceSave()
            }
            .onAppear {
                // Mark the view as active — any post-load callbacks will check this
                // flag before doing work, so late-firing completions after exit are no-ops.
                isViewActive = true
                appearedAt = Date()

                // The global default only picks the mode for a book's FIRST
                // open; from then on the book keeps whatever mode it was last
                // read in, even if the default changes later.
                if !isSampleText, let docId = documentId,
                   LibraryManager.shared.documents.first(where: { $0.id == docId })?.readerMode == nil {
                    persistCurrentMode()
                }
                
                // Unlock orientation for RSVP view
                OrientationManager.orientationLock = .allButUpsideDown
                
                // An unfinished tutorial always restarts from the beginning so the
                // checkpoint/gate sequence runs a clean, complete pass
                let effectiveStartIndex = (isSampleText && !hasCompletedTutorial) ? 0 : startIndex

                // Set initial progress immediately so early exits don't overwrite saved index
                viewModel.currentIndex = effectiveStartIndex
                
                // Start auto-hide timer for Reading Mode
                if currentMode == .reading {
                    toggleReadingUI()
                }
                
                // Use async loading for large documents to avoid blocking UI
                viewModel.loadTextAsync(
                    text,
                    startingAt: effectiveStartIndex,
                    fontName: settings.fontName,
                    fontSizeMultiplier: settings.fontSizeMultiplier
                ) {
                    // Guard: if the user exited before loading finished, skip post-load
                    // setup — the correct index was already saved from onDisappear.
                    guard isViewActive else { return }

                    // Setup navigation points after loading
                    if let docId = documentId,
                       let doc = LibraryManager.shared.documents.first(where: { $0.id == docId }) {
                        viewModel.setNavigationPoints(doc.navigationPoints)
                        viewModel.setPositionHistory(doc.positionHistory)
                        // Restore smart-pacing familiarity (faded by time away).
                        // doc.lastReadDate still holds the previous session's
                        // date here — progress updates only start after load.
                        viewModel.seedRarityFamiliarity(doc.rarityFamiliarity ?? [:], lastReadDate: doc.lastReadDate)
                        // If it's sample text, inject the tutorial figure programmatically,
                        // anchored to the end of "...no copy-pasting needed."
                        if isSampleText {
                            if let neededIndex = viewModel.words.firstIndex(where: { $0.hasPrefix("needed") }) {
                                let extensionScreenFigure = FigureAnnotation(
                                    id: UUID(),
                                    wordIndex: neededIndex + 1,
                                    caption: "These steps are always in Settings, under Safari Extension.",
                                    imageFileName: "tutorial_extension_screen"
                                )
                                viewModel.setFigureAnnotations([extensionScreenFigure])
                            }
                            // Arm the gated tutorial on the first pass only —
                            // once completed/skipped, the doc plays like any other
                            if !hasCompletedTutorial {
                                tutorial.requestResume = {
                                    guard !showContextPeek, wordToDefine == nil,
                                          !viewModel.isPlaying else { return }
                                    viewModel.play()
                                }
                                tutorial.attach(viewModel: viewModel)
                                viewModel.shouldAdvance = { [weak tutorial] index in
                                    tutorial?.shouldAdvance(pastIndex: index) ?? true
                                }
                            }
                        } else {
                            viewModel.setFigureAnnotations(doc.figureAnnotations)
                        }
                        openContentsIfNewBook()
                    } else {
                        // Generate page-based navigation for documents without stored nav points
                        let pages = PageChunker.createPages(from: viewModel.words)
                        viewModel.setNavigationPoints(pages)
                    }
                }
                viewModel.wordsPerMinute = initialWPM
                
                // Bind the periodic progress updates from the view model
                viewModel.onProgressUpdate = { [weak viewModel] index, wpm in
                    if let docId = documentId {
                        LibraryManager.shared.updateProgress(
                            for: docId,
                            wordIndex: index,
                            wpm: wpm
                        )
                        if let viewModel {
                            LibraryManager.shared.updateRarityFamiliarity(
                                for: docId,
                                counts: viewModel.rarityFamiliaritySnapshot
                            )
                        }
                    }
                }

                // Persist position snapshots (sample text keeps in-memory history only)
                viewModel.onSnapshotRecorded = { snapshot in
                    if let docId = documentId {
                        LibraryManager.shared.recordPositionSnapshot(for: docId, snapshot)
                    }
                }
            }
            .onDisappear {
                // Mark the view as inactive so any still-running async work
                // (e.g. late-completing loadTextAsync) doesn't clobber saved state.
                isViewActive = false
                
                // Re-lock to portrait when leaving
                OrientationManager.orientationLock = .portrait
                saveProgress()
                
                // Force an immediate synchronous disk write so progress is never
                // lost to the debounce window, regardless of how the user exits.
                LibraryManager.shared.forceSave()
                
                // Safely access UIApplication.shared for extensions
                if let sharedApp = UIApplication.perform(NSSelectorFromString("sharedApplication"))?.takeUnretainedValue() as? UIApplication {
                    sharedApp.isIdleTimerDisabled = false
                }
            }
            .onChange(of: viewModel.isPlaying) { _, isPlaying in
                if let sharedApp = UIApplication.perform(NSSelectorFromString("sharedApplication"))?.takeUnretainedValue() as? UIApplication {
                    sharedApp.isIdleTimerDisabled = isPlaying
                }
            }
            .onChange(of: viewModel.currentIndex) { _, newIndex in
                if newIndex >= viewModel.totalWords - 1 && viewModel.totalWords > 0 {
                    // Document reached the end, show UI automatically
                    withAnimation { showUI = true }
                }
                if isSampleText {
                    tutorial.applyRampIfNeeded(currentIndex: newIndex)
                    // The playback loop increments one past the last word when
                    // the final word's display time elapses
                    if newIndex >= viewModel.totalWords && viewModel.totalWords > 0 {
                        tutorial.documentDidFinish()
                    }
                }

                // Auto-dismiss the "Return to position" pill once the user has
                // read ~100 words past the spot they jumped to
                if showReturnPrompt, !isScrubbing, let dest = pillJumpDestinationIndex,
                   newIndex - dest > 100 {
                    withAnimation(.easeOut(duration: 0.3)) {
                        showReturnPrompt = false
                    }
                    preScrubIndex = nil
                    pillJumpDestinationIndex = nil
                }

                // While picking a start word, the default follows the user's
                // scrolling (currentIndex only moves on user scrolls) so
                // "Start here" always means the visible highlight.
                if isWordPickerActive, pickerSelectedWordIndex != newIndex {
                    pickerSelectedWordIndex = newIndex
                }
            }
            .statusBarHidden(!showUI)
            .sheet(isPresented: $showChapterList) {
                chapterListSheet()
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    sessionMode: currentMode,
                    previewWord: viewModel.words.indices.contains(viewModel.currentIndex)
                        ? viewModel.words[viewModel.currentIndex]
                        : viewModel.currentWord
                )
                    .presentationDragIndicator(.visible)
                    .presentationBackground(settings.backgroundColor)
            }
            .sheet(isPresented: $showSearch) {
                wordSearchCover()
            }
        }
        // Swiping out: the whole reader slides with the finger, a soft
        // shadow on its left edge over the library underneath.
        .background(alignment: .leading) {
            if exitDragOffset > 0 {
                LinearGradient(colors: [.clear, .black.opacity(0.18)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 16)
                    .offset(x: -16)
                    .ignoresSafeArea()
            }
        }
        .offset(x: exitDragOffset)
        // A drag the system cancelled never reaches onEnded; its gesture
        // state still resets, so clean up here.
        .onChange(of: peekZoneGestureLive) { _, live in
            guard !live, peekZoneDragActive else { return }
            let wasExit = edgeDragIntent == .exit
            peekZoneDragActive = false
            edgeDragIntent = .none
            if !wasExit {
                peekBaseIndex = peekIndex
                peekDragOffset = 0
            }
            settleInterruptedExitDrag(resume: true)
        }
        .onChange(of: exitSwipeGestureLive) { _, live in
            if !live { settleInterruptedExitDrag(resume: true) }
        }
    }
    
    // MARK: - Chrome styling

    /// Reading mode needs the top chrome separated from scrolling text. On
    /// iOS 26 a fade (like the system scroll-edge effect) keeps the glass
    /// buttons floating; earlier systems keep the opaque band.
    @ViewBuilder
    private var topBarBackground: some View {
        if currentMode != .reading {
            Color.clear
        } else if #available(iOS 26.0, *) {
            LinearGradient(
                stops: [
                    .init(color: settings.backgroundColor, location: 0),
                    // Solid behind the buttons and progress title, then fade.
                    .init(color: settings.backgroundColor, location: 0.78),
                    .init(color: settings.backgroundColor.opacity(0), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .padding(.bottom, -24)
            .ignoresSafeArea(edges: .top)
        } else {
            settings.backgroundColor
                .ignoresSafeArea(edges: .top)
        }
    }

    /// Mirror of `topBarBackground` for the reading-mode bottom capsule:
    /// on iOS 26 text fades out beneath the glass pill and progress bar
    /// instead of showing through around them. Earlier systems already get
    /// an opaque band from `ReadingBottomBarBackground`.
    @ViewBuilder
    private var bottomBarBackground: some View {
        if #available(iOS 26.0, *) {
            LinearGradient(
                stops: [
                    .init(color: settings.backgroundColor.opacity(0), location: 0),
                    .init(color: settings.backgroundColor, location: 0.45),
                    .init(color: settings.backgroundColor, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .padding(.top, -16)
            .ignoresSafeArea(edges: .bottom)
        } else {
            Color.clear
        }
    }

    /// Icon colour for reader chrome. On iOS 26 the icons sit on glass, so
    /// they follow the theme's secondary text colour for contrast in dark
    /// themes; earlier systems keep the original flat grey.
    /// Shows the skip mark, glowing from `point` (global coordinates) when
    /// the skip came from a tap in the reader. Skipping the same way again
    /// while it's up (or still fading) adds on (10, 20, 30…) instead of
    /// starting over.
    private func showSkip(_ direction: SkipFlash.Direction, at point: CGPoint? = nil) {
        if var flash = skipFlash, flash.direction == direction {
            flash.seconds += 10
            flash.tick += 1
            flash.origin = point
            flash.leaving = false
            skipFlash = flash
        } else {
            skipFlash = SkipFlash(direction: direction, seconds: 10, tick: 0, origin: point, id: UUID())
        }
        skipFlashHide?.cancel()
        guard let id = skipFlash?.id else { return }
        // After a beat the glow dissolves; it's removed once it's gone,
        // unless another skip brought it back in meanwhile.
        let hide = DispatchWorkItem {
            guard skipFlash?.id == id else { return }
            skipFlash?.leaving = true
            DispatchQueue.main.asyncAfter(deadline: .now() + SkipIndicator.exitDuration + 0.05) {
                if skipFlash?.id == id, skipFlash?.leaving == true { skipFlash = nil }
            }
        }
        skipFlashHide = hide
        // A longer run gets a little longer to read its total.
        let hold = (skipFlash?.seconds ?? 10) >= 20 ? 1.1 : 0.9
        DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: hide)
    }

    private var chromeIconColor: Color {
        if #available(iOS 26.0, *) { return settings.secondaryTextColor }
        return Color(hex: "555555")
    }

    /// Glass needs a little breathing room from the screen edge and between
    /// grouped icons; the pre-glass layout had neither.
    private var chromeEdgeInset: CGFloat {
        if #available(iOS 26.0, *) { return 12 }
        return 0
    }

    private var chromeGroupPadding: CGFloat {
        if #available(iOS 26.0, *) { return 4 }
        return 0
    }

    private var chromeBottomSpacing: CGFloat {
        if #available(iOS 26.0, *) { return 14 }
        return 24
    }

    private var chromeReadingSpacing: CGFloat {
        if #available(iOS 26.0, *) { return 16 }
        return 40
    }

    private func saveProgress() {
        if let docId = documentId {
            // If the text hasn't finished loading yet (words is empty), fall back
            // to startIndex so an early exit never overwrites the saved position with 0.
            let indexToSave = viewModel.words.isEmpty ? startIndex : viewModel.currentIndex
            LibraryManager.shared.updateProgress(
                for: docId,
                wordIndex: indexToSave,
                wpm: viewModel.wordsPerMinute
            )
            LibraryManager.shared.updateRarityFamiliarity(
                for: docId,
                counts: viewModel.rarityFamiliaritySnapshot
            )
        }
    }
    

    /// Opens search.
    private func searchButton(size: CGFloat) -> some View {
        Button(action: {
            viewModel.pause()
            uiHideTimer?.invalidate()
            withAnimation { showUI = true }
            showSearch = true
        }) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(chromeIconColor)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(ScaleButtonStyle())
    }

    /// Opens the contents.
    private func sectionsButton(size: CGFloat) -> some View {
        Button(action: {
            viewModel.pause()
            uiHideTimer?.invalidate()
            withAnimation { showUI = true }
            chapterListDetent = .medium
            showChapterList = true
        }) {
            Image(systemName: "list.bullet")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(chromeIconColor)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(ScaleButtonStyle())
    }

    private func chapterListSheet() -> some View {
        ChapterListView(viewModel: viewModel, isPresented: $showChapterList, bookTitle: bookTitle)
            .presentationDetents([.medium, .large], selection: $chapterListDetent)
            .presentationDragIndicator(.visible)
            .presentationBackground(settings.backgroundColor)
    }

    private var bookTitle: String? {
        guard !isSampleText, let documentId else { return nil }
        return LibraryManager.shared.documents.first(where: { $0.id == documentId })?.name
    }

    /// First open of a new book: once the reader is on screen, bring up the
    /// contents full height so the
    /// reader chooses where to start. Dismissing it keeps word 0. Books
    /// with only word-count pages have nothing to choose from.
    private func openContentsIfNewBook() {
        guard opensContentsOnLoad else { return }
        opensContentsOnLoad = false
        let realEntries = viewModel.navigationPoints.filter { $0.type != .page }
        guard realEntries.count >= 2, viewModel.currentIndex == 0 else { return }
        // Wait out the reader's push transition, but no longer: a big book
        // may already have spent that long tokenizing.
        let wait = max(0.1, 0.45 - Date().timeIntervalSince(appearedAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            guard isViewActive, !showChapterList, !viewModel.isPlaying else { return }
            uiHideTimer?.invalidate()
            withAnimation { showUI = true }
            chapterListDetent = .large
            showChapterList = true
        }
    }

    private func saveProgressAndExit() {
        saveProgress()
        onExit()
    }

    // MARK: - Swipe to Exit

    enum EdgeDragIntent { case none, undecided, exit }

    /// Moves the reader with the finger. The first call takes hold of the
    /// swipe and pauses reading; later calls follow left and right.
    private func trackExitDrag(_ value: DragGesture.Value) {
        if exitDragOrigin == nil {
            exitDragOrigin = value.translation.width
            if viewModel.isPlaying {
                resumeAfterExitDrag = true
                viewModel.pause()
            }
        }
        exitDragOffset = max(0, value.translation.width - (exitDragOrigin ?? 0))
    }

    /// On release: past halfway, or flung right, the reader slides out and
    /// closes; otherwise it springs back and reading carries on.
    private func endExitDrag(_ value: DragGesture.Value, screenWidth: CGFloat) {
        guard let origin = exitDragOrigin else { return }
        exitDragOrigin = nil
        let projected = value.predictedEndTranslation.width - origin
        let flung = value.velocity.width > 400 && projected > screenWidth * 0.35
        if exitDragOffset > screenWidth * 0.5 || flung {
            resumeAfterExitDrag = false
            withAnimation(.easeOut(duration: 0.22)) {
                exitDragOffset = screenWidth
            } completion: {
                // Already off screen: close without the cover's slide-down.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { saveProgressAndExit() }
            }
        } else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                exitDragOffset = 0
            }
            if resumeAfterExitDrag {
                resumeAfterExitDrag = false
                viewModel.play()
            }
        }
    }

    /// The exit swipe was cut off without a release (touch cancelled, app
    /// left): spring back open like letting go early. `resume` restarts
    /// reading if the swipe paused it; not when the app is leaving.
    private func settleInterruptedExitDrag(resume: Bool) {
        // Nil once released (sliding out or springing back already).
        guard exitDragOrigin != nil else { return }
        // One drag ended but the other still has the finger: keep following.
        if resume && (peekZoneGestureLive || exitSwipeGestureLive) { return }
        exitDragOrigin = nil
        edgeDragIntent = .none
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            exitDragOffset = 0
        }
        if resumeAfterExitDrag {
            resumeAfterExitDrag = false
            if resume { viewModel.play() }
        }
    }
    
    private func hideContextPeek() {
        withAnimation(.easeOut(duration: 0.3)) {
            showContextPeek = false
        }
        peekDragOffset = 0
        peekBaseIndex = 0
        wasPlayingBeforePeek = false
        tutorial.reportPeekDismissed()
    }

    // MARK: - Context Peek scrolling

    /// One word row plus the space under it.
    private static let peekRowPitch: CGFloat = 52
    /// Extra space a chapter divider opens between two words.
    private static let peekDividerSpace: CGFloat = 34
    /// Drag distance per word, the same across a chapter boundary as
    /// anywhere else: the wheel never makes you push harder at a divider.
    private static let peekSensitivity: CGFloat = 30
    /// One generator for the chapter tick, kept warm while the wheel is
    /// open so the tap lands on the frame the divider passes the centre.
    private static let peekChapterTick = UISelectionFeedbackGenerator()

    /// Moves the wheel for a drag of `translation` points from
    /// `peekBaseIndex`: one word per `peekSensitivity` points, with the
    /// leftover drift carried by `peekDragOffset`. Chapter boundaries cost
    /// nothing extra; crossing one only ticks.
    private func scrollPeek(translation: CGFloat) {
        let total = viewModel.totalWords
        guard total > 0 else { return }
        let step = Self.peekSensitivity
        let words = Int(-translation / step) // dragging up reads ahead
        let index = max(0, min(peekBaseIndex + words, total - 1))

        // Wake the Taptic Engine as a drag starts and after each word, so
        // a crossing ticks on time rather than after a cold start.
        var wake = peekDragOffset == 0
        if index != peekIndex {
            let lo = min(index, peekIndex), hi = max(index, peekIndex)
            if PeekWheelLayout.hasStart(in: viewModel.chapterBreakStarts, after: lo, through: hi) {
                Self.peekChapterTick.selectionChanged()
            }
            peekIndex = index
            wake = true
        }
        if wake { Self.peekChapterTick.prepare() }
        peekDragOffset = translation.truncatingRemainder(dividingBy: step)
    }

    /// Ends a wheel drag: the next drag continues from the word now at the
    /// centre. Letting go partway into a chapter-crossing step eases the
    /// column back instead of snapping it through the divider's space.
    private func settlePeek() {
        let glided = abs(peekColumnOffset) > Self.peekSensitivity * 0.3 + 0.5
        peekBaseIndex = peekIndex
        if glided {
            withAnimation(.easeOut(duration: 0.15)) { peekDragOffset = 0 }
        } else {
            peekDragOffset = 0
        }
    }

    /// How far the wheel's column follows the finger between word steps.
    /// Normally 30% of the leftover drag. On the step that crosses a
    /// chapter boundary the column also glides through the divider's extra
    /// space with the finger, so the divider meets the centre line just as
    /// the step lands and the step itself is no bigger than any other.
    private var peekColumnOffset: CGFloat {
        let leftover = peekDragOffset // (-step, step); < 0 reading ahead
        var offset = leftover * 0.3
        let next = leftover < 0 ? peekIndex + 1 : (leftover > 0 ? peekIndex - 1 : peekIndex)
        if next != peekIndex, next >= 0, next < viewModel.totalWords,
           PeekWheelLayout.hasStart(in: viewModel.chapterBreakStarts,
                                    after: min(next, peekIndex), through: max(next, peekIndex)) {
            offset += leftover / Self.peekSensitivity * Self.peekDividerSpace
        }
        return offset
    }

    // MARK: - Reader Mode Switching

    private func toggleMode() {
        if currentMode == .rsvp {
            // RSVP -> Reading: the current word's paragraph anchors to the top
            // and NormalReadingView highlights the exact word on appear.
            viewModel.pause()
            restoreExactLineOnEntry = false
            currentMode = .reading
            persistCurrentMode()
            uiHideTimer?.invalidate()
            withAnimation { showUI = true }
        } else if isWordPickerActive {
            // Toggling while picking = cancel; stay in reading mode untouched.
            cancelWordPicker()
        } else {
            enterWordPickerState()
        }
    }

    private func persistCurrentMode() {
        if let docId = documentId {
            LibraryManager.shared.setReaderMode(currentMode, for: docId)
        }
    }

    private func enterWordPickerState() {
        viewModel.pause()
        uiHideTimer?.invalidate()
        withAnimation { showUI = true }
        // Default = the current position (first fully visible word if the
        // user has scrolled, the exact word otherwise).
        pickerSelectedWordIndex = viewModel.currentIndex
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            isWordPickerActive = true
        }
    }

    private func handleWordPicked(_ globalIndex: Int) {
        pickerSelectedWordIndex = globalIndex
        let impact = UIImpactFeedbackGenerator(style: .light)
        impact.impactOccurred()
        // Let the highlight flash on the chosen word before switching.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            confirmWordPickerSelection()
        }
    }

    private func confirmWordPickerSelection() {
        guard isWordPickerActive, let index = pickerSelectedWordIndex else { return }
        // goToIndex BEFORE flipping the mode: the departure snapshot uses the
        // reading position, and NormalReadingView's onDisappear then
        // force-saves the picked index.
        viewModel.goToIndex(index)
        withAnimation(.easeOut(duration: 0.2)) {
            isWordPickerActive = false
        }
        pickerSelectedWordIndex = nil
        currentMode = .rsvp
        persistCurrentMode()
    }

    private func cancelWordPicker() {
        withAnimation(.easeOut(duration: 0.2)) {
            isWordPickerActive = false
        }
        pickerSelectedWordIndex = nil
    }

    private func toggleReadingUI() {
        // The picker banner lives in the UI chrome — don't hide it mid-pick.
        guard !isWordPickerActive else { return }
        if showUI {
            uiHideTimer?.invalidate()
            uiHideTimer = nil
            withAnimation { showUI = false }
        } else {
            withAnimation { showUI = true }
            uiHideTimer?.invalidate()
            uiHideTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
                withAnimation { showUI = false }
            }
        }
    }
    
    /// The ••• menu is open: stop the auto-hide timer so the top bar
    /// doesn't fade out from under it.
    private func holdChromeForMenu() {
        uiHideTimer?.invalidate()
        uiHideTimer = nil
    }

    /// The ••• menu closed: resume auto-hiding where it would normally run,
    /// unless a menu action opened something that keeps the chrome up.
    private func releaseChromeAfterMenu() {
        DispatchQueue.main.async {
            guard showUI, !showSettings, uiHideTimer == nil,
                  currentMode == .reading || viewModel.isPlaying else { return }
            uiHideTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
                withAnimation { showUI = false }
            }
        }
    }

    private func handlePlayPause() {
        if isScrubbing || showContextPeek {
            return
        }

        tutorial.reportCenterTap()
        // While a checkpoint waits for its gesture, tapping must not push past the gate
        if tutorial.blocksPlayback {
            return
        }

        // Tapping the chapter title card starts the chapter right away.
        if viewModel.chapterBreak != nil, viewModel.isPlaying {
            viewModel.skipChapterBreak()
            return
        }

        viewModel.togglePlayPause()

        // Cancel any existing timer
        uiHideTimer?.invalidate()
        
        // If now playing, start timer to hide UI after 2 seconds
        if viewModel.isPlaying {
            uiHideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
                withAnimation {
                    showUI = false
                }
            }
        } else {
            // If paused, show UI immediately
            withAnimation {
                showUI = true
            }
        }
    }
    
    private func jumpToWordAndDismiss(_ index: Int) {
        // Jump to the selected word
        viewModel.skipForward(by: index - viewModel.currentIndex)
        
        // Hide the peek overlay
        withAnimation(.easeOut(duration: 0.3)) {
            showContextPeek = false
        }
        peekDragOffset = 0
        peekBaseIndex = 0
        wasPlayingBeforePeek = false
        tutorial.reportPeekDismissed()

        // Stay paused - user will click play when ready
    }
    
    /// Screen position for a tutorial checkpoint hint. Side hints match the
    /// placement of the first-launch speed/peek hints; center hints sit below
    /// the displayed word.
    private func tutorialHintPoint(for position: TutorialController.HintPosition, in geo: GeometryProxy) -> CGPoint {
        switch position {
        case .center:
            return CGPoint(x: geo.size.width * 0.5, y: geo.size.height * 0.66)
        case .rightEdge:
            return CGPoint(x: geo.size.width * 0.85, y: geo.size.height * 0.55)
        case .leftEdge:
            return CGPoint(x: geo.size.width * 0.15, y: geo.size.height * 0.55)
        }
    }

    /// Calculate horizontal offset to center the ORP letter for context peek
    private func calculateORPOffset(for word: String, in geometry: GeometryProxy) -> CGFloat {
        guard word.count > 1 else { return 0 }
        
        let font = FontMetricsCache.shared.font(name: settings.fontName, size: 40 * settings.fontSizeMultiplier)
        let orpOffset = FontMetricsCache.shared.orpOffset(for: word, fontName: settings.fontName, fontSize: 40 * settings.fontSizeMultiplier)
        let wordWidth = word.size(withFont: font).width
        
        // Calculate offset to position ORP at center
        return (wordWidth / 2) - orpOffset
    }
    
    // MARK: - Figure Overlay Views (extracted from body to reduce type-check complexity)
    
    @ViewBuilder
    private func wordSearchCover() -> some View {
        WordSearchView(
            viewModel: viewModel,
            isPresented: $showSearch,
            documentId: isSampleText ? nil : documentId,
            bookTitle: bookTitle
        )
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(settings.backgroundColor)
    }
    
    @ViewBuilder
    private func figureHalfScreenOverlay(geo: GeometryProxy) -> some View {
        if showFigureViewer, !showFigureExpanded {
            VStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    settings.backgroundColor.opacity(0.92)
                    
                    VStack(spacing: 12) {
                        Spacer().frame(height: 50)
                        
                        if let image = figureImage {
                            Image(uiImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxHeight: geo.size.height * 0.35)
                                .cornerRadius(8)
                                .shadow(color: Color.black.opacity(0.2), radius: 8, x: 0, y: 4)
                                .onTapGesture {
                                    viewModel.pause()
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                        showFigureExpanded = true
                                    }
                                }
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "photo")
                                    .font(.system(size: 40))
                                    .foregroundColor(settings.mutedTextColor)
                                Text("Loading figure...")
                                    .font(.custom("EBGaramond-Regular", size: 14))
                                    .foregroundColor(settings.mutedTextColor)
                            }
                            .frame(height: geo.size.height * 0.25)
                        }
                        
                        if let caption = viewModel.figureToShow?.caption {
                            Text(caption)
                                .font(.custom("EBGaramond-Italic", size: 15))
                                .foregroundColor(settings.secondaryTextColor)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                                .lineLimit(3)
                        }
                        
                        Text("Tap image to expand")
                            .font(.custom("EBGaramond-Regular", size: 12))
                            .foregroundColor(settings.mutedTextColor)
                        
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)

                    Button(action: { closeFigureViewer() }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .light))
                            .foregroundColor(settings.textColor)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(settings.backgroundColor.opacity(0.8)).overlay(Circle().stroke(settings.textColor.opacity(0.2), lineWidth: 1)))
                    }
                    .padding(.top, 14)
                    .padding(.trailing, 14)
                }
                .frame(height: geo.size.height * 0.5)
                .gesture(
                    DragGesture(minimumDistance: 40)
                        .onEnded { value in
                            if abs(value.translation.width) + abs(value.translation.height) > 80 { closeFigureViewer() }
                        }
                )
                
                Color.clear
                    .frame(height: geo.size.height * 0.5)
                    .allowsHitTesting(false)
            }
            .transition(.move(edge: .top).combined(with: .opacity))
            .zIndex(50)
        }
    }
    
    @ViewBuilder
    private func figureExpandedOverlay() -> some View {
        if showFigureExpanded {
            ZStack {
                Color.black.opacity(0.95)
                    .ignoresSafeArea()
                    .onTapGesture { dismissExpandedFigure() }
                
                if let image = figureImage {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .scaleEffect(figureZoomScale)
                        .offset(figurePanOffset)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    figureZoomScale = figureLastZoomScale * value.magnification
                                }
                                .onEnded { _ in
                                    figureLastZoomScale = max(1.0, figureZoomScale)
                                    figureZoomScale = figureLastZoomScale
                                    if figureZoomScale <= 1.0 {
                                        withAnimation(.spring(response: 0.3)) {
                                            figurePanOffset = .zero
                                            figureLastPanOffset = .zero
                                        }
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { value in
                                    if figureZoomScale > 1.0 {
                                        figurePanOffset = CGSize(
                                            width: figureLastPanOffset.width + value.translation.width,
                                            height: figureLastPanOffset.height + value.translation.height
                                        )
                                    }
                                }
                                .onEnded { value in
                                    if figureZoomScale > 1.0 {
                                        figureLastPanOffset = figurePanOffset
                                    } else if abs(value.translation.width) + abs(value.translation.height) > 100 {
                                        dismissExpandedFigure()
                                    }
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.3)) {
                                if figureZoomScale > 1.0 {
                                    figureZoomScale = 1.0
                                    figureLastZoomScale = 1.0
                                    figurePanOffset = .zero
                                    figureLastPanOffset = .zero
                                } else {
                                    figureZoomScale = 2.5
                                    figureLastZoomScale = 2.5
                                }
                            }
                        }
                }
                
                VStack {
                    HStack {
                        Spacer()
                        Button(action: { dismissExpandedFigure() }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 18, weight: .light))
                                .foregroundColor(.white)
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(Color.black.opacity(0.6)))
                        }
                        .padding(.top, 20)
                        .padding(.trailing, 20)
                    }
                    Spacer()
                    
                    if let caption = viewModel.figureToShow?.caption {
                        Text(caption)
                            .font(.custom("EBGaramond-Italic", size: 16))
                            .foregroundColor(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 40)
                    }
                }
            }
            .transition(.opacity)
            .zIndex(200)
        }
    }
    
    // MARK: - Figure Viewer Methods
    
    private func openFigureViewer() {
        guard let figure = viewModel.figureToShow ?? viewModel.figureAnnotations.first,
              let docId = documentId else { return }
        
        // Pause reading
        viewModel.pause()
        uiHideTimer?.invalidate()
        withAnimation { showUI = true }
        
        // Load figure image from disk
        figureImage = LibraryManager.shared.loadFigureImage(for: docId, fileName: figure.imageFileName)
        
        // Show the overlay
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            showFigureViewer = true
        }
    }
    
    private func closeFigureViewer() {
        viewModel.dismissCurrentFigure()
        withAnimation(.easeOut(duration: 0.25)) {
            showFigureViewer = false
            showFigureExpanded = false
        }
        figureImage = nil
        resetFigureZoom()
    }
    
    private func dismissExpandedFigure() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            showFigureExpanded = false
        }
        resetFigureZoom()
    }
    
    private func resetFigureZoom() {
        figureZoomScale = 1.0
        figureLastZoomScale = 1.0
        figurePanOffset = .zero
        figureLastPanOffset = .zero
    }
}

// MARK: - Scale Button Style
struct ScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.85 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

#Preview {
    RSVPView(
        text: "This is a sample text for testing the RSVP speed reading functionality.",
        documentId: nil,
        startIndex: 0,
        initialWPM: 300,
        onExit: {}
    )
}


/// Reading-mode bottom controls: a floating glass capsule on iOS 26 (text
/// scrolls beneath it), the original full-width opaque band before that.
private struct ReadingBottomBarBackground: ViewModifier {
    let color: Color

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .padding(.horizontal, 12)
                .glassBackground(in: Capsule())
                .padding(.bottom, 20)
        } else {
            content
                .frame(maxWidth: .infinity)
                .padding(.bottom, 24)
                .padding(.top, 8)
                .background(color)
        }
    }
}
