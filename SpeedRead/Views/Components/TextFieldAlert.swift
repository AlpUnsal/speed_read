import SwiftUI

extension View {
    /// Native system alert with a single text field (rename / new folder).
    /// Uses the platform alert so it gets Liquid Glass on iOS 26 and the
    /// standard look everywhere else.
    func textFieldAlert(
        _ title: String,
        isPresented: Binding<Bool>,
        text: Binding<String>,
        placeholder: String,
        actionTitle: String,
        onSave: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) -> some View {
        alert(title, isPresented: isPresented) {
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.sentences)
            Button("Cancel", role: .cancel, action: onCancel)
            Button(actionTitle, action: onSave)
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}
