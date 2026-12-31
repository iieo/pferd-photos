import SwiftUI

/// What just happened, below the title of the screen. What can be taken back stays until the person goes on.
@Observable
final class Receipts {
    static let shared = Receipts()

    /// Returns what to say when not everything could be taken back.
    typealias Undo = () async throws -> String?

    struct Receipt: Identifiable {
        let id = UUID()
        let text: String
        var undo: Undo?
    }

    private(set) var current: Receipt?
    private(set) var isUndoing = false
    @ObservationIgnored private var timer: Task<Void, Never>?

    /// Whether a message appears for what can be taken back. Without it the change is only felt and read out.
    private static let offersUndo = false

    func show(_ text: String, undo: Undo? = nil) {
        timer?.cancel()
        guard undo == nil || Self.offersUndo else {
            current = nil
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return AccessibilityNotification.Announcement(text).post()
        }
        current = Receipt(text: text, undo: undo)
        AccessibilityNotification.Announcement(undo == nil ? text : String(localized: "\(text). Oben kannst du es rückgängig machen.")).post()
        guard undo == nil else { return }
        timer = Task {
            try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 12 : 5))
            if !Task.isCancelled { current = nil }
        }
    }

    /// The person goes on with something else.
    func clear() {
        guard !isUndoing else { return }
        timer?.cancel()
        current = nil
    }

    func undo() {
        guard let undo = current?.undo, !isUndoing else { return }
        isUndoing = true
        Task {
            let text: String
            do { text = try await undo() ?? String(localized: "Rückgängig gemacht") } catch { text = ErrorText.text(error) }
            isUndoing = false
            show(text)
        }
    }
}

/// Lies above what follows and takes no room, so nothing below it moves. It goes by itself or with its button.
struct ReceiptBar: View {
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    private var receipts: Receipts { .shared }

    var body: some View {
        Color.clear.frame(height: 0).overlay(alignment: .top) {
            if let receipt = receipts.current {
                bar(receipt)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .transition(.opacity)
            }
        }
        .zIndex(1)
        .animation(reducesMotion ? nil : .easeOut(duration: 0.2), value: receipts.current?.id)
    }

    @ViewBuilder
    private func bar(_ receipt: Receipts.Receipt) -> some View {
        let line = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 12))
        HStack(alignment: .top, spacing: 0) {
            line {
                Text(receipt.text).font(.brand(15, .medium)).fixedSize(horizontal: false, vertical: true).padding(.vertical, 12).accessibilityIdentifier("receipt")
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if receipt.undo != nil {
                    Button("Rückgängig") { receipts.undo() }
                        .font(.brand(15, .semibold))
                        .underline()
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                        .disabled(receipts.isUndoing)
                        .opacity(receipts.isUndoing ? 0.4 : 1)
                        .accessibilityIdentifier("undo")
                }
            }
            if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Button { receipts.clear() } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityLabel("Meldung schließen")
            .accessibilityIdentifier("close-receipt")
        }
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .foregroundStyle(Theme.ink)
        .background(Theme.sheet, in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line) }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
    }
}
