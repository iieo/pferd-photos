import Photos
import SwiftUI

struct ScreenHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.brand(32, .bold, relativeTo: .largeTitle))
                .tracking(-0.8)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(minHeight: 60)
    }
}

struct IconButton: View {
    let icon: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct SectionTitle: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.brand(19, .semibold, relativeTo: .title3))
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 16)
    }
}

/// Icon, name and value on one line. Used as the label of buttons and links.
/// A few choices side by side. Their words do not grow, so for very large text it is a menu.
private struct Choices: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize { content.pickerStyle(.menu).dynamicTypeSize(...DynamicTypeSize.accessibility2).padding(.leading, -12).frame(maxWidth: .infinity, alignment: .leading) } else { content.pickerStyle(.segmented) }
    }
}

extension View {
    func pickerStyleForChoices() -> some View { modifier(Choices()) }
}

extension EnvironmentValues {
    /// Lower where many rows should fit on one screen.
    @Entry var rowHeight: CGFloat = 50
}

struct RowLabel: View {
    let icon: String
    let title: LocalizedStringKey
    var value: String = ""
    var leadsSomewhere = true
    @Environment(\.rowHeight) private var rowHeight
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 14) {
            // The words need the room more than the sign.
            if !typeSize.isAccessibilitySize {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 24)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.brand(16, .medium))
                    .multilineTextAlignment(.leading)
                if typeSize.isAccessibilitySize, !value.isEmpty { Text(value).font(.brand(15)).foregroundStyle(Theme.muted) }
            }
            Spacer(minLength: 8)
            if !typeSize.isAccessibilitySize, !value.isEmpty {
                Text(value).font(.brand(15)).foregroundStyle(Theme.muted)
            }
            if leadsSomewhere {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: rowHeight)
        .contentShape(.rect)
        // One size below the largest, "Bildschirmfotos" would be cut in two otherwise.
        .dynamicTypeSize(...DynamicTypeSize.accessibility4)
    }
}

struct Line: View {
    var body: some View { Theme.line.frame(height: 1).accessibilityHidden(true) }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.brand(17, .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? Theme.onButton : Theme.muted)
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .frame(minHeight: 50)
            .background(isEnabled ? Theme.button : Theme.pale, in: .capsule)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct EmptyMessage: View {
    let icon: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        ContentUnavailableView {
            Label { Text(title).font(.brand(20, .semibold, relativeTo: .title3)) } icon: { Image(systemName: icon) }
        } description: {
            Text(message).font(.brand(16)).foregroundStyle(Theme.muted)
        }
    }
}

/// A square preview that fills the space it is given.
struct Thumbnail: View {
    let item: PhotoItem?
    var pixels: CGFloat = 480
    @State private var image: UIImage?

    var body: some View {
        Theme.pale
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill().accessibilityIgnoresInvertColors()
                } else if item == nil {
                    Image(systemName: "photo").font(.system(size: 22)).foregroundStyle(Theme.muted)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: item?.id) {
                guard let item else { image = nil; return }
                let blurred = item.backup.flatMap(BackupMedia.blurred)
                if let blurred { image = blurred }
                let loaded = await ImageLoader.image(for: item, pixels: CGSize(width: pixels, height: pixels), fill: true)
                if !Task.isCancelled { image = loaded ?? blurred }
            }
    }
}

nonisolated enum ImageLoader {
    static func image(for item: PhotoItem, pixels: CGSize, fill: Bool) async -> UIImage? {
        switch item {
        case .device(let asset): await image(for: asset, pixels: pixels, fill: fill)
        case .backup(let photo): await BackupMedia.image(for: photo, pixels: max(pixels.width, pixels.height))
        }
    }

    /// Delivers one finished image, or `nil` when it cannot be loaded or the task is cancelled.
    static func image(for asset: PHAsset, pixels: CGSize, fill: Bool, onProgress: (@Sendable (Double) -> Void)? = nil) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = fill ? .fast : .none
        options.isNetworkAccessAllowed = true
        if let onProgress { options.progressHandler = { progress, _, _, _ in onProgress(progress) } }
        let request = RequestBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let id = PHImageManager.default().requestImage(
                    for: asset, targetSize: pixels, contentMode: fill ? .aspectFill : .aspectFit, options: options
                ) { @Sendable image, _ in
                    request.finish { continuation.resume(returning: image) }
                }
                request.set(id)
            }
        } onCancel: {
            request.cancel()
        }
    }

    static func video(for asset: PHAsset) async -> sending AVPlayerItem? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { @Sendable item, _ in
                continuation.resume(returning: item)
            }
        }
    }
}

struct SearchField: View {
    @Binding var text: String
    let prompt: LocalizedStringKey
    let label: LocalizedStringKey
    @FocusState private var isTyping: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .medium)).foregroundStyle(Theme.muted).accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(Theme.muted))
                .font(.brand(17))
                .focused($isTyping)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityLabel(label)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Suche leeren")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, text.isEmpty ? 16 : 4)
        .frame(minHeight: 50)
        .background(Theme.pale, in: .capsule)
        .onTapGesture { isTyping = true }
    }
}
