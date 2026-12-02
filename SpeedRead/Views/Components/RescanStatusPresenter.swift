import SwiftUI

/// Shows "Re-scan Chapters" progress (a glass HUD that also blocks touches,
/// so the book can't be opened mid-scan) and the result alert.
///
/// Applied to the root view and to sheets that offer the menu item (folder
/// detail), because an alert attached to the root can't appear over a sheet.
struct RescanStatusPresenter: ViewModifier {
    @ObservedObject private var libraryManager = LibraryManager.shared
    @ObservedObject private var settings = SettingsManager.shared

    func body(content: Content) -> some View {
        content
            .overlay {
                if case .running(let name) = libraryManager.rescanStatus {
                    ZStack {
                        // Swallow touches: opening the book while its text is
                        // being replaced would desync the reader's indices.
                        Color.black.opacity(0.12)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {}

                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.large)
                                .tint(settings.textColor)
                            Text("Re-scanning chapters…")
                                .font(.custom("EBGaramond-Regular", size: 17))
                                .foregroundColor(settings.textColor)
                            Text(name)
                                .font(.custom("EBGaramond-Regular", size: 14))
                                .foregroundColor(settings.mutedTextColor)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 22)
                        .frame(maxWidth: 280)
                        .glassBackground(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: libraryManager.rescanStatus)
            .alert(finished?.title ?? "", isPresented: isFinished) {
                Button("OK", role: .cancel) { libraryManager.rescanStatus = nil }
            } message: {
                Text(finished?.message ?? "")
            }
    }

    private var finished: (title: String, message: String)? {
        if case .finished(let title, let message) = libraryManager.rescanStatus {
            return (title, message)
        }
        return nil
    }

    private var isFinished: Binding<Bool> {
        Binding(
            get: { finished != nil },
            set: { if !$0, finished != nil { libraryManager.rescanStatus = nil } }
        )
    }
}

extension View {
    func rescanStatusPresenter() -> some View {
        modifier(RescanStatusPresenter())
    }
}
