import SwiftUI

extension View {
    /// A small dialog with one text field (rename, new folder), drawn by the
    /// app in its own theme. The system alert lays its text field out off
    /// centre on newer iOS versions, so it is not used.
    func textFieldAlert(
        _ title: String,
        isPresented: Binding<Bool>,
        text: Binding<String>,
        placeholder: String,
        actionTitle: String,
        onSave: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) -> some View {
        modifier(TextFieldDialogPresenter(
            title: title, isPresented: isPresented, text: text,
            placeholder: placeholder, actionTitle: actionTitle,
            onSave: onSave, onCancel: onCancel))
    }
}

/// Puts the dialog over everything, in a clear full-screen cover shown
/// without the cover's slide: the dialog animates itself.
private struct TextFieldDialogPresenter: ViewModifier {
    let title: String
    @Binding var isPresented: Bool
    @Binding var text: String
    let placeholder: String
    let actionTitle: String
    let onSave: () -> Void
    let onCancel: () -> Void

    @State private var coverShown = false

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $coverShown) {
                TextFieldDialog(
                    title: title, text: $text, placeholder: placeholder, actionTitle: actionTitle,
                    onSave: onSave, onCancel: onCancel,
                    finish: { set(false) })
                .presentationBackground(.clear)
            }
            .onChange(of: isPresented) { _, shown in
                if shown != coverShown { setCover(shown) }
            }
            .onAppear { if isPresented { setCover(true) } }
    }

    private func set(_ shown: Bool) {
        isPresented = shown
        setCover(shown)
    }

    private func setCover(_ shown: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { coverShown = shown }
    }
}

private struct TextFieldDialog: View {
    let title: String
    @Binding var text: String
    let placeholder: String
    let actionTitle: String
    let onSave: () -> Void
    let onCancel: () -> Void
    let finish: () -> Void

    @ObservedObject private var settings = SettingsManager.shared
    @FocusState private var focused: Bool
    @State private var shown = false
    @State private var closing = false

    private var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(shown ? 0.4 : 0)
                .ignoresSafeArea()
                .onTapGesture { close(saving: false) }

            VStack(spacing: 18) {
                Text(title)
                    .font(.custom("EBGaramond-Regular", size: 23))
                    .foregroundColor(settings.textColor)

                TextField("", text: $text, prompt: Text(placeholder).foregroundColor(settings.mutedTextColor))
                    .font(.custom("EBGaramond-Regular", size: 19))
                    .foregroundColor(settings.textColor)
                    .tint(settings.accentColor)
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .focused($focused)
                    .onSubmit { if !isEmpty { close(saving: true) } }
                    .padding(.horizontal, 16)
                    .frame(height: 50)
                    .background(settings.buttonBackgroundColor,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                HStack(spacing: 10) {
                    button("Cancel",
                           background: settings.buttonBackgroundColor,
                           foreground: settings.textColor) {
                        close(saving: false)
                    }
                    button(actionTitle,
                           background: settings.primaryButtonBackgroundColor,
                           foreground: settings.primaryButtonTextColor) {
                        close(saving: true)
                    }
                    .disabled(isEmpty)
                    .opacity(isEmpty ? 0.4 : 1)
                }
            }
            .padding(22)
            .frame(maxWidth: 340)
            .background(settings.cardBackgroundColor,
                        in: RoundedRectangle(cornerRadius: 30, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .strokeBorder(settings.cardBorderColor, lineWidth: 1)
            )
            .padding(.horizontal, 32)
            .scaleEffect(shown ? 1 : 0.94)
            .opacity(shown ? 1 : 0)
        }
        .onAppear {
            withAnimation(.spring(duration: 0.3, bounce: 0)) { shown = true }
            focused = true
        }
    }

    private func button(_ title: String, background: Color, foreground: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.custom("EBGaramond-Regular", size: 19))
                .foregroundColor(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(background, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func close(saving: Bool) {
        guard !closing else { return }
        closing = true
        focused = false
        withAnimation(.easeOut(duration: 0.18)) {
            shown = false
        } completion: {
            if saving { onSave() } else { onCancel() }
            finish()
        }
    }
}
