import SwiftUI

/// A photo that can be looked at and chosen, each with its own button.
struct ChoiceTile: View {
    let item: PhotoItem
    /// Below the picture.
    var note: String?
    let isChosen: Bool
    let open: () -> Void
    let choose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: open) {
                Color.clear.aspectRatio(1, contentMode: .fit).overlay { Thumbnail(item: item, pixels: 360) }.clipShape(.rect(cornerRadius: 12)).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(DateText.accessibilityLabel(for: item))
            .accessibilityValue(note ?? "")
            .overlay(alignment: .topTrailing) {
                Button(action: choose) {
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24, weight: .medium))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isChosen ? .black : .white)
                        .background(.black.opacity(isChosen ? 0 : 0.35), in: .circle)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Auswählen")
                .accessibilityValue(DateText.accessibilityLabel(for: item))
                .accessibilityAddTraits(isChosen ? .isSelected : [])
                .accessibilityIdentifier("choose-photo")
            }
            if let note {
                HStack(spacing: 4) {
                    Text(note).font(.brand(13, .medium, relativeTo: .footnote))
                    Spacer(minLength: 0)
                    if item.isVideo { Text(DateText.duration(item.duration)).font(.brand(13, relativeTo: .footnote)).foregroundStyle(Theme.muted) }
                }
                .monospacedDigit()
                .accessibilityHidden(true)
            }
        }
    }
}
