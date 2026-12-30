import Photos
import SwiftUI

struct DateEditor: View {
    let item: PhotoItem
    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(item: PhotoItem) {
        self.item = item
        _date = State(initialValue: item.date ?? .now)
    }

    var body: some View {
        SheetPage(title: "Datum ändern") {
            VStack(alignment: .leading, spacing: 12) {
                DatePicker("Datum ändern", selection: $date, in: ...Date.now)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .padding(.horizontal, 8)
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle").font(.brand(15)).foregroundStyle(Theme.danger).padding(.horizontal, 16)
                }
                Button(action: save) { Text("Sichern").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isSaving || date == item.date)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func save() {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                switch item {
                case .device(let asset): try await LibraryEdits.setDate(date, for: asset)
                case .backup(let photo): try await Account.shared.setDate(date, of: photo)
                }
                dismiss()
            } catch {
                errorMessage = ErrorText.text(error)
                AccessibilityNotification.Announcement(ErrorText.text(error)).post()
            }
        }
    }
}
