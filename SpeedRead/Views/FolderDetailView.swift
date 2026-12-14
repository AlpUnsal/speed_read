import SwiftUI

// Shared sort option enum
enum FolderSortOption: Int {
    case newestFirst = 0
    case oldestFirst = 1
    case titleAZ = 2
}

struct FolderDetailView: View {
    let folder: DocumentFolder? // nil means 'Library (No Folder)'
    @Binding var selectedDocument: ReadingDocument?
    @Binding var isReading: Bool
    @Environment(\.dismiss) var dismiss

    @ObservedObject var libraryManager = LibraryManager.shared
    @ObservedObject var settings = SettingsManager.shared

    @State private var documentToRename: ReadingDocument?
    @State private var newDocumentName: String = ""
    @State private var documentForFolderSelection: ReadingDocument?
    /// A book was picked: the reader opens once this sheet has fully gone
    /// (it can't present while the sheet is still closing).
    @State private var openWhenClosed = false
    @AppStorage("folderSortOption") private var sortOptionRaw: Int = FolderSortOption.newestFirst.rawValue

    private var sortOption: FolderSortOption {
        FolderSortOption(rawValue: sortOptionRaw) ?? .newestFirst
    }

    var folderName: String {
        folder?.name ?? "All Books"
    }

    var folderDocuments: [ReadingDocument] {
        let docs: [ReadingDocument]
        if let folder = folder {
            docs = libraryManager.documents.filter { $0.folderId == folder.id }
        } else {
            // "All Books" shows everything
            docs = libraryManager.documents
        }

        switch sortOption {
        case .newestFirst:
            return docs
        case .oldestFirst:
            return docs.reversed()
        case .titleAZ:
            return docs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                settings.backgroundColor
                    .ignoresSafeArea()

                if folderDocuments.isEmpty {
                    SheetEmptyState(
                        symbol: "folder",
                        title: "Nothing here yet",
                        message: "Long-press any book and choose Move\u{00A0}to\u{00A0}Folder."
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(folderDocuments) { document in
                                DocumentRow(
                                    document: document,
                                    onContinue: {
                                        selectedDocument = document
                                        openWhenClosed = true
                                        dismiss()
                                    },
                                    onRestart: {
                                        libraryManager.resetProgress(for: document.id)
                                        if var doc = libraryManager.getDocument(id: document.id) {
                                            doc.currentWordIndex = 0
                                            selectedDocument = doc
                                        }
                                        openWhenClosed = true
                                        dismiss()
                                    },
                                    onRename: {
                                        newDocumentName = document.name
                                        documentToRename = document
                                    },
                                    onDelete: {
                                        withAnimation {
                                            libraryManager.deleteDocument(document)
                                        }
                                    },
                                    onMoveToFolder: {
                                        documentForFolderSelection = document
                                    },
                                    onRemoveFromFolder: folder != nil ? {
                                        libraryManager.assignDocument(id: document.id, to: nil)
                                    } : nil
                                )
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 20)
                    }
                }
            }
            .navigationTitle(folderName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Same as every sheet: sort on the left, close on the right.
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton { dismiss() }
                }

                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            withAnimation { sortOptionRaw = FolderSortOption.newestFirst.rawValue }
                        } label: {
                            Label("Newest First", systemImage: sortOption == .newestFirst ? "checkmark" : "")
                        }

                        Button {
                            withAnimation { sortOptionRaw = FolderSortOption.oldestFirst.rawValue }
                        } label: {
                            Label("Oldest First", systemImage: sortOption == .oldestFirst ? "checkmark" : "")
                        }

                        Button {
                            withAnimation { sortOptionRaw = FolderSortOption.titleAZ.rawValue }
                        } label: {
                            Label("Title A–Z", systemImage: sortOption == .titleAZ ? "checkmark" : "")
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 16, weight: .regular))
                            .foregroundColor(settings.accentColor)
                    }
                }
            }
            // Sheets and Popups
            .sheet(item: Binding<FolderSelectionItem?>(
                get: { documentForFolderSelection.map { FolderSelectionItem(document: $0) } },
                set: { documentForFolderSelection = $0?.document }
            )) { item in
                FolderSelectionView(
                    document: item.document,
                    onSelect: { selectedFolder in
                        libraryManager.assignDocument(id: item.document.id, to: selectedFolder?.id)
                        documentForFolderSelection = nil
                    },
                    onCancel: {
                        documentForFolderSelection = nil
                    }
                )
                .appSheetStyle()
            }
            
        }
        .onDisappear {
            if openWhenClosed { isReading = true }
        }
        .textFieldAlert(
            "Rename Document",
            isPresented: Binding(
                get: { documentToRename != nil },
                set: { if !$0 { documentToRename = nil } }
            ),
            text: $newDocumentName,
            placeholder: "Document name",
            actionTitle: "Save",
            onSave: {
                if let doc = documentToRename, !newDocumentName.trimmingCharacters(in: .whitespaces).isEmpty {
                    libraryManager.renameDocument(id: doc.id, newName: newDocumentName.trimmingCharacters(in: .whitespaces))
                }
                documentToRename = nil
            }
        )
        .gesture(
            DragGesture()
                .onEnded { value in
                    // Dismiss if swiping right from the left edge
                    if value.startLocation.x < 50 && value.translation.width > 50 {
                        dismiss()
                    }
                }
        )
        // The root's alert can't show over this sheet.
        .rescanStatusPresenter()
    }
}
