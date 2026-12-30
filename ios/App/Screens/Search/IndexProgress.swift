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

    var body: some View {
        Toggle(isOn: Binding(get: { index.isOn }, set: { index.setOn($0) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Inhalte erkennen").font(.brand(16, .medium))
                Text(detail).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
            }
        }
        .toggleStyle(InkToggleStyle())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityIdentifier("content-search")
    }

    private var detail: LocalizedStringKey {
        #if targetEnvironment(simulator)
        "Für Suche und Stapel, nur auf diesem Gerät. Motive erkennt nur ein echtes iPhone, nicht der Simulator."
        #else
        "Für Suche und Stapel, nur auf diesem Gerät."
        #endif
    }
}
