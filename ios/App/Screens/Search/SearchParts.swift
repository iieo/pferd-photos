import SwiftUI

/// What the search was understood as. A tap takes it away.
struct SearchParts: View {
    let parts: [SearchPart]
    let remove: (SearchPart) -> Void

    var body: some View {
        SearchChips {
            ForEach(parts) { part in
                Button { remove(part) } label: {
                    HStack(spacing: 7) {
                        Text(part.label).font(.brand(15, .medium)).lineLimit(1)
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
                    }
                    .searchChip()
                }
                .accessibilityLabel(part.label)
                .accessibilityHint("Entfernt das aus der Suche.")
                .accessibilityIdentifier("search-part")
            }
        }
    }
}

/// Searches that find something in the own photos.
struct SearchIdeas: View {
    let ideas: [String]
    let choose: (String) -> Void

    var body: some View {
        SearchChips {
            ForEach(ideas, id: \.self) { idea in
                Button { choose(idea) } label: { Text(idea).font(.brand(15, .medium)).lineLimit(1).searchChip() }
                    .accessibilityHint("Sucht danach.")
                    .accessibilityIdentifier("search-idea")
            }
        }
    }
}

/// As tall without a chip as with one, so that nothing below moves when they come and go.
private struct SearchChips<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Text(verbatim: " ").font(.brand(15, .medium)).searchChip().hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) { content }.buttonStyle(.plain).padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .padding(.bottom, 6)
    }
}

private extension View {
    func searchChip() -> some View {
        padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.pale, in: .capsule)
            .frame(minHeight: 44)
            .contentShape(.rect)
    }
}
