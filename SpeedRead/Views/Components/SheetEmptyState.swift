import SwiftUI

/// The one empty state every sheet uses (Inbox, folders): a quiet symbol
/// tile, a title and a line of help, centred in the space the sheet has.
struct SheetEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        VStack(spacing: 22) {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(settings.textColor.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(settings.textColor.opacity(0.08), lineWidth: 0.5)
                )
                .frame(width: 76, height: 76)
                .overlay(
                    Image(systemName: symbol)
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(settings.secondaryTextColor)
                )

            VStack(spacing: 8) {
                Text(title)
                    .font(.custom("EBGaramond-Regular", size: 24))
                    .foregroundStyle(settings.textColor)
                Text(message)
                    .font(.custom("EBGaramond-Regular", size: 17))
                    .foregroundStyle(settings.mutedTextColor)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .frame(maxWidth: 270)
            }
        }
        .accessibilityElement(children: .combine)
        // Optically centred: a touch above the true middle, which reads as
        // low on a tall sheet.
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
