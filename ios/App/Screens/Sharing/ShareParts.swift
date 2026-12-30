import PhotoClient
import SwiftUI

/// Two lines with a sign, for people, links and what else belongs to an album.
struct DetailRow: View {
    let icon: String
    let title: Text
    var detail: Text?
    var isWarning = false
    var leadsSomewhere = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 14) {
            if !typeSize.isAccessibilitySize { Image(systemName: isWarning ? "exclamationmark.triangle" : icon).font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 1) {
                title.font(.brand(16, .medium)).multilineTextAlignment(.leading)
                if let detail { detail.font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).multilineTextAlignment(.leading) }
            }
            Spacer(minLength: 8)
            if leadsSomewhere { Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 54)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .dynamicTypeSize(...DynamicTypeSize.accessibility4)
    }
}

/// Shares, and asks first if some files have to stay out because they could tell a place.
struct SafeShareButton: View {
    let title: LocalizedStringKey
    var isEnabled = true
    let id: String
    /// With `true` the files that are not safe leave the album first.
    let work: (Bool) async throws -> Void
    @State private var unsafe: Int?

    var body: some View {
        if let unsafe {
            VStack(alignment: .leading, spacing: 12) {
                Label("Nicht alles wird geteilt", systemImage: "exclamationmark.triangle").font(.brand(17, .semibold))
                Hint("Bei \(unsafe) Dateien ließ sich der Aufnahmeort nicht sicher entfernen. Sie kommen aus diesem Album heraus und bleiben in deiner Sicherung.")
                WorkButton(title: "Die übrigen teilen", id: "\(id)-rest") { try await work(true) }
            }
        } else {
            WorkButton(title: title, isEnabled: isEnabled, id: id) {
                do { try await work(false) } catch ClientError.LocationNotRemoved(let count) { unsafe = Int(count) }
            }
        }
    }
}

struct RolePicker: View {
    @Binding var role: AlbumRole

    var body: some View {
        Picker("Was darf die Person?", selection: $role) {
            Text("Ansehen").tag(AlbumRole.viewer)
            Text("Auch hinzufügen").tag(AlbumRole.contributor)
        }
        .pickerStyleForChoices()
    }
}

extension AlbumMember {
    var note: Text {
        if isUnexpected { return Text("Nicht von dir hinzugefügt") }
        if trust == .changed { return Text("Schlüssel geändert, bitte vergleichen") }
        return switch role {
        case .owner: Text("Besitzt das Album")
        case .contributor: Text("Darf ansehen und hinzufügen")
        case .viewer: Text("Darf ansehen")
        }
    }
}
