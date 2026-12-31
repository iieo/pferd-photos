import SwiftUI

/// How far the look through all photos is. Only shown while something is missing.
struct IndexProgress: View {
    @Environment(PhotoIndex.self) private var index

    var body: some View {
        if index.isOn, index.done < index.total, let text {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: Double(index.done), total: Double(index.total)).tint(Theme.ink)
                Text(text).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("index-progress")
        }
    }

    private var text: LocalizedStringKey? {
        switch index.status {
        case .working: "\(index.done) von \(index.total) Fotos durchgesehen. Gefundenes erscheint sofort."
        case .paused(.lowPower): "\(index.done) von \(index.total) Fotos durchgesehen. Im Stromsparmodus ist Pause."
        case .paused(.battery): "\(index.done) von \(index.total) Fotos durchgesehen. Weiter geht es, wenn der Akku geladen wird."
        case .paused(.warm): "\(index.done) von \(index.total) Fotos durchgesehen. Das Gerät ist warm und bekommt eine Pause."
        case .paused(.wifi): "\(index.done) von \(index.total) Fotos durchgesehen. Die übrigen liegen in der Sicherung und warten auf WLAN."
        case .off, .done: nil
        }
    }
}

/// Switches the look at contents off and forgets everything it found.
struct IndexToggle: View {
    @Environment(PhotoIndex.self) private var index
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var asksToForget = false

    var body: some View {
        Toggle(isOn: Binding(get: { index.isOn }, set: { if $0 { index.setOn(true) } else { asksToForget = true } })) {
            HStack(spacing: 14) {
                if !typeSize.isAccessibilitySize { Image(systemName: "text.viewfinder").font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Inhalte erkennen").font(.brand(16, .medium))
                    Text(detail).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                }
            }
        }
        .toggleStyle(InkToggleStyle())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityIdentifier("content-search")
        .alert("„Inhalte erkennen“ ausschalten?", isPresented: $asksToForget) {
            Button("Ausschalten", role: .destructive) { index.setOn(false) }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Deine Fotos bleiben. Gelöscht wird, was die App über sie herausgefunden hat: Motive, Orte und Text im Bild und welche Bilder unscharf sind. Stapel lösen sich auf, auch deine Auswahl darin geht verloren. Nach dem Einschalten werden alle Fotos neu durchgesehen.")
        }
    }

    private var detail: LocalizedStringKey {
        #if targetEnvironment(simulator)
        "Für Suche und Stapel, nur auf diesem Gerät. Schlagwörter zu Motiven gibt es nur auf einem echten iPhone, nicht im Simulator."
        #else
        "Für Suche und Stapel, nur auf diesem Gerät."
        #endif
    }
}
