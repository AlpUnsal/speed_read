import SwiftUI

struct ContentView: View {
    @ObservedObject var libraryManager = LibraryManager.shared
    @ObservedObject var settings = SettingsManager.shared
    @ObservedObject var deviceScanner = DeviceBookScanner.shared
    @State private var showDocumentPicker = false
    @State private var showSettings = false
    @State private var showLibrary = false
    @State private var currentDocument: ReadingDocument? = nil
    @State private var isReading = false
    /// Once, after the first web article shared in: the Safari steps.
    @State private var showSafariNudge = false
    @State private var showContent = false
    @State private var selectedTab = 1
    @State private var isProcessingDocument = false
    @State private var explorePagerLocked = false
    @State private var showFolderPicker = false
    @State private var showContentLoadError = false
    // Plain @State (not @StateObject): the pager reports every frame while
    // swiping, and only the tab bar should re-render for that.
    @State private var pagerProgress = PagerProgress()
    @AppStorage("hasLaunchedBefore") private var hasLaunchedBefore = false
    @AppStorage("hasAddedSample") private var hasAddedSample = false
    
    // Download completion popup state
    @State private var showDownloadActionPopup = false
    @State private var newlyDownloadedDocument: ReadingDocument? = nil
    @State private var documentToAssignFolder: ReadingDocument? = nil
    
    // Most recent document for Resume feature
    private var mostRecentDocument: ReadingDocument? {
        libraryManager.documents.first
    }
    
    /// The open book: shown while reading, and gone (closing the reader)
    /// when set to nil.
    private var readingDocument: Binding<ReadingDocument?> {
        Binding(
            get: { isReading ? currentDocument : nil },
            set: { if $0 == nil { isReading = false } }
        )
    }

    private func readerScreen(for presented: ReadingDocument) -> some View {
        // The latest copy (re-mapped positions replace it while open).
        let doc = currentDocument?.id == presented.id ? currentDocument! : presented
        return ZStack {
            Color.clear
                .onAppear { libraryManager.openDocumentId = doc.id }
                .onDisappear { if libraryManager.openDocumentId == doc.id { libraryManager.openDocumentId = nil } }
            if libraryManager.readerNeedsPreparation(doc.id) {
                // Saved positions from an older tokenizer: re-map them
                // first (well under a second), then open from the
                // re-mapped document.
                settings.backgroundColor.ignoresSafeArea().onAppear {
                    libraryManager.prepareForReading(doc.id) {
                        if currentDocument?.id == doc.id {
                            currentDocument = libraryManager.documents.first { $0.id == doc.id } ?? doc
                        }
                    }
                }
            } else if let text = libraryManager.loadContent(for: doc.id) {
                RSVPView(
                    text: text,
                    documentId: doc.id,
                    startIndex: doc.currentWordIndex,
                    initialWPM: doc.wordsPerMinute,
                    isSampleText: doc.name == "Tutorial",
                    onExit: { isReading = false }
                )
            } else {
                // Content file unreadable — back out instead of
                // presenting a silently blank reader.
                Color.clear.onAppear {
                    isReading = false
                    showContentLoadError = true
                }
            }
        }
    }

    var body: some View {
        ZStack {
            settings.backgroundColor
                .ignoresSafeArea()
            
            ZStack(alignment: .bottom) {
                TabView(selection: $selectedTab) {
                    LibraryView(
                        selectedDocument: $currentDocument,
                        isPresented: .constant(true),
                        isReading: $isReading
                    )
                    .tag(0)
                    
                    HomeView(
                        showSettings: $showSettings,
                        showContent: $showContent,
                        currentDocument: $currentDocument,
                        isReading: $isReading
                    )
                    .tag(1)
                    
                    ExploreView()
                        .tag(2)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea(edges: .bottom)
                .onChange(of: selectedTab) { _, newTab in
                    #if !APPEXTENSION
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    #endif
                    // Insurance: never leave the pager locked after
                    // navigating away from Explore (tag 2) via the tab
                    // bar mid-scroll — its idle event may not arrive.
                    if newTab != 2 {
                        explorePagerLocked = false
                    }
                    // The paged TabView sometimes drops a selection change
                    // (seen right after launch and as a system sheet
                    // closes), leaving the tab bar on one tab and the page
                    // on another. Once the move should be over, line the
                    // page up with the tab if it isn't already.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard selectedTab == newTab, pagerProgress.progress == nil else { return }
                        pagerProgress.settle(on: newTab)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToHomeTab"))) { _ in
                    withAnimation(.easeInOut(duration: 0.3)) {
                        selectedTab = 1
                    }
                }
                // Explore locks the pager while its browse list is in
                // motion so a catch-touch's horizontal drag can't slide
                // the page (the carousels can't receive that touch).
                .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExplorePagerLock"))) { note in
                    explorePagerLocked = (note.userInfo?["locked"] as? Bool) ?? false
                }
                // Disable the UIKit scroll view backing the paged TabView during drag
                .background(
                    TabViewScrollDisabler(disabled: libraryManager.isDraggingDocument || explorePagerLocked)
                )
                .background(PagerProgressObserver(pager: pagerProgress))
                
                // Custom Floating Liquid Glass Tab Bar
                CustomTabBar(selectedTab: $selectedTab, showDocumentPicker: $showDocumentPicker, pager: pagerProgress) {
                    #if !APPEXTENSION
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    #endif
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            if isProcessingDocument {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(settings.textColor)
                    Text("Downloading…")
                        .font(.custom("EBGaramond-Regular", size: 17))
                        .foregroundColor(settings.textColor)
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .glassBackground(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .preferredColorScheme(settings.theme.colorScheme)
        .rescanStatusPresenter()
        .alert(
            "Added to Library",
            isPresented: $showDownloadActionPopup,
            presenting: newlyDownloadedDocument
        ) { doc in
            Button("Read Now") {
                newlyDownloadedDocument = nil
                currentDocument = doc
                withAnimation(.easeInOut(duration: 0.3)) {
                    isReading = true
                }
            }
            Button("Add to Folder") {
                newlyDownloadedDocument = nil
                // Let the alert finish dismissing before presenting the sheet.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    documentToAssignFolder = doc
                }
            }
            Button("Not Now", role: .cancel) {
                newlyDownloadedDocument = nil
            }
        } message: { doc in
            Text(doc.name)
        }
        .animation(.easeInOut(duration: 0.2), value: isProcessingDocument)
        // The reader: iOS's own full-screen presentation, sliding up to
        // open and back down to close. The tabs stay alive underneath, and
        // show through when the reader is swiped out sideways (the reader
        // paints its own background, so the cover itself is clear).
        .fullScreenCover(item: readingDocument, onDismiss: {
            currentDocument = nil
            // Someone who shares web articles in hasn't found the Safari
            // extension yet: show them, once, as they finish reading one.
            if SafariExtensionStatus.takeNudge() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showSafariNudge = true }
            }
        }) { doc in
            readerScreen(for: doc)
                .presentationBackground(.clear)
        }
        .sheet(isPresented: $showSafariNudge) {
            SafariSetupSheet(intro: "Next time, skip the share sheet. Axilo can open any article right in Safari, in two taps. It takes a minute to set up, once.")
                .appSheetStyle()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .appSheetStyle()
        }
        .sheet(item: $documentToAssignFolder) { doc in
            FolderSelectionView(
                document: doc,
                onSelect: { folder in
                    libraryManager.assignDocument(id: doc.id, to: folder?.id)
                    documentToAssignFolder = nil
                },
                onCancel: {
                    documentToAssignFolder = nil
                }
            )
            .appSheetStyle()
        }
        .sheet(isPresented: $showDocumentPicker) {
            DocumentPicker { pickedDoc in
                showDocumentPicker = false
                let fileName = pickedDoc.url.deletingPathExtension().lastPathComponent
                
                // Check if document already exists by current name or original name
                if let existingDoc = libraryManager.documents.first(where: { $0.name == fileName || $0.originalName == fileName }) {
                    currentDocument = existingDoc
                    withAnimation(.easeInOut(duration: 0.3)) {
                        isReading = true
                    }
                    return
                }
                
                // If content is already present (small text files), use it.
                if let availableContent = pickedDoc.content {
                    let doc = libraryManager.addDocument(name: fileName, content: availableContent, sourceBookmark: pickedDoc.bookmark)
                    newlyDownloadedDocument = doc
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                        showDownloadActionPopup = true
                    }
                } else {
                    isProcessingDocument = true
                    // Content is nil, meaning we need to parse it asynchronously
                    // Show some loading state or just process in background while sheet dismisses
                    Task {
                        // Offload parsing to background
                        if let result = await Task.detached(priority: .userInitiated, operation: {
                            return DocumentParser.parseWithNavigation(url: pickedDoc.url)
                        }).value {
                            
                            // Back on Main Actor
                            await MainActor.run {
                                    let doc = libraryManager.addDocument(
                                        name: result.title ?? fileName, 
                                        content: result.text, 
                                        sourceBookmark: pickedDoc.bookmark,
                                        navigationPoints: result.navigationPoints,
                                        figureAnnotations: result.figures,
                                        figureImages: result.figureImages
                                    )
                                currentDocument = doc
                                isProcessingDocument = false
                                newlyDownloadedDocument = doc
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                                    showDownloadActionPopup = true
                                }
                            }
                        } else {
                             // Handle failure (e.g. show alert)
                             print("Failed to parse document async")
                             await MainActor.run {
                                 isProcessingDocument = false
                             }
                        }
                        
                        // Clean up temp file
                        try? FileManager.default.removeItem(at: pickedDoc.url)
                    }
                }
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            FolderPicker { url in
                showFolderPicker = false
                deviceScanner.saveFolderBookmark(for: url)
                deviceScanner.scan()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowFolderPicker"))) { _ in
            showFolderPicker = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("DownloadAndReadBook")), perform: { notification in
            guard let userInfo = notification.userInfo,
                  let url = userInfo["url"] as? URL,
                  let title = userInfo["title"] as? String else { return }
            
            let ext = userInfo["ext"] as? String ?? "txt"
            let coverURL = userInfo["coverURL"] as? URL
            downloadAndOpenBook(url: url, title: title, ext: ext, coverURL: coverURL)
        })
        .onAppear {
            withAnimation(.easeOut(duration: 0.5).delay(0.1)) {
                showContent = true
            }
            
            // Auto-scan linked folder for books
            if deviceScanner.hasFolderAccess {
                deviceScanner.scan()
            }

            // First-launch: auto-open the sample text in the reader.
            // Only for genuinely fresh installs — v1.x upgraders have
            // hasAddedSample set (or an existing library) and must land on
            // their books, not get pushed into the tutorial.
            if !hasLaunchedBefore {
                hasLaunchedBefore = true
                if !hasAddedSample && libraryManager.documents.isEmpty {
                    hasAddedSample = true
                    let doc = LibraryManager.shared.addDocument(name: "Tutorial", content: SampleText.content)
                    currentDocument = doc
                    // Small delay to let the UI settle before transitioning
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            isReading = true
                        }
                    }
                }
            }
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        .alert("Couldn't Open Document", isPresented: $showContentLoadError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("This document's text couldn't be loaded. Try importing it again.")
        }
    }
    
    // MARK: - Downloading
    
    private func downloadAndOpenBook(url: URL, title: String, ext: String, coverURL: URL? = nil) {
        // Check if document already exists
        if let existingDoc = libraryManager.documents.first(where: { $0.name == title || $0.originalName == title }) {
            currentDocument = existingDoc
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(.easeInOut(duration: 0.3)) {
                    isReading = true
                }
            }
            return
        }
        
        isProcessingDocument = true
        // Show a loading indicator ideally, but for now we'll just download in the background
        Task {
            do {
                // Falls back to the PGLAF mirror when gutenberg.org refuses
                // (it rate-limits with long 503 blocks); non-200 throws.
                let data = try await GutenbergMirror.data(from: url, timeout: 30)
                
                // Temporary file to let the parser try to parse it
                let tempDir = FileManager.default.temporaryDirectory
                let safeTitle = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                let tempFileURL = tempDir.appendingPathComponent("\(safeTitle).\(ext)")
                try data.write(to: tempFileURL)
                
                // Parse it (we can reuse existing DocumentParser)
                if let result = await Task.detached(priority: .userInitiated, operation: {
                    return DocumentParser.parseWithNavigation(url: tempFileURL)
                }).value {
                    // Back on main
                    await MainActor.run {
                        let doc = libraryManager.addDocument(
                            name: result.title ?? title,
                            content: result.text,
                            sourceBookmark: nil,
                            navigationPoints: result.navigationPoints,
                            figureAnnotations: result.figures,
                            figureImages: result.figureImages
                        )
                        
                        if let coverURL = coverURL {
                            Task.detached {
                                if let coverImage = await CoverImageCache.shared.image(for: coverURL) {
                                    ThumbnailManager.shared.saveManualThumbnail(image: coverImage, for: doc.id)
                                }
                            }
                        }
                        
                        isProcessingDocument = false
                        newlyDownloadedDocument = doc
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            showDownloadActionPopup = true
                        }
                    }
                } else {
                    await MainActor.run { isProcessingDocument = false }
                }
                
                // Cleanup
                try? FileManager.default.removeItem(at: tempFileURL)
                
            } catch {
                print("Failed to download text: \(error)")
                await MainActor.run { isProcessingDocument = false }
            }
        }
    }
    
    // MARK: - URL Handling
    
    private func handleOpenURL(_ url: URL, retryCount: Int = 0) {
        if url.isFileURL {
            let fileName = url.deletingPathExtension().lastPathComponent
            
            if let existingDoc = libraryManager.documents.first(where: { $0.name == fileName || $0.originalName == fileName }) {
                currentDocument = existingDoc
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        isReading = true
                    }
                }
                return
            }
            
            isProcessingDocument = true
            Task {
                if let result = await Task.detached(priority: .userInitiated, operation: {
                    return DocumentParser.parseWithNavigation(url: url)
                }).value {
                    await MainActor.run {
                        let doc = libraryManager.addDocument(
                            name: result.title ?? fileName, 
                            content: result.text, 
                            sourceBookmark: nil,
                            navigationPoints: result.navigationPoints,
                            figureAnnotations: result.figures,
                            figureImages: result.figureImages
                        )
                        isProcessingDocument = false
                        newlyDownloadedDocument = doc
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            showDownloadActionPopup = true
                        }
                    }
                } else {
                     await MainActor.run { isProcessingDocument = false }
                }
            }
            return
        }

        guard url.scheme == "axilo",
              url.host == "open",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let idString = components.queryItems?.first(where: { $0.name == "id" })?.value,
              let id = UUID(uuidString: idString)
        else { return }
        
        // Force reload from disk
        libraryManager.refresh()
        libraryManager.objectWillChange.send()
        
        if let doc = libraryManager.getDocument(id: id) {
            currentDocument = doc
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                withAnimation(.easeInOut(duration: 0.3)) {
                    isReading = true
                }
            }
        } else if retryCount < 3 {
             // Retry mechanism for race condition
             print("Document not found yet, retrying... (\(retryCount + 1)/3)")
             DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                 handleOpenURL(url, retryCount: retryCount + 1)
             }
        }
    }
}

// MARK: - Color Extension
extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

// MARK: - TabView Scroll Disabler
/// Finds the UIScrollView or UICollectionView backing a paged TabView and disables its scroll
/// when a drag-and-drop operation is active. This uses the view's window
/// to traverse down the entire hierarchy, avoiding `UIApplication.shared`
/// which is unavailable in app extensions.
struct TabViewScrollDisabler: UIViewRepresentable {
    let disabled: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            guard let window = uiView.window else { return }
            findPagingScrollViews(in: window).forEach { scrollView in
                scrollView.isScrollEnabled = !disabled
            }
        }
    }

    private func findPagingScrollViews(in view: UIView) -> [UIScrollView] {
        var result: [UIScrollView] = []
        if let scrollView = view as? UIScrollView {
            // Only the real tab pager. The old full-width+horizontal
            // fallback (for iOS 16/17 collection views without paging set)
            // also matched the Explore carousels and browse list, disabling
            // the very views the user was trying to scroll.
            if scrollView.isPagingEnabled {
                result.append(scrollView)
            }
        }
        for subview in view.subviews {
            result.append(contentsOf: findPagingScrollViews(in: subview))
        }
        return result
    }
}

#Preview {
    ContentView()
}
