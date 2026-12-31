import SwiftUI

/// The outline of a map while the real one is arranged. A wave of light runs from person to person.
struct PeopleMapLoading: View {
    private struct Dot {
        let x: CGFloat
        let y: CGFloat
        let radius: CGFloat
        let name: CGFloat
    }

    private static let dots = [
        Dot(x: 0.2, y: 0.12, radius: 25, name: 62), Dot(x: 0.58, y: 0.1, radius: 22, name: 50), Dot(x: 0.4, y: 0.27, radius: 27, name: 70),
        Dot(x: 0.8, y: 0.34, radius: 24, name: 56), Dot(x: 0.55, y: 0.48, radius: 31, name: 74), Dot(x: 0.18, y: 0.52, radius: 23, name: 52),
        Dot(x: 0.82, y: 0.64, radius: 25, name: 64), Dot(x: 0.34, y: 0.73, radius: 27, name: 58), Dot(x: 0.66, y: 0.84, radius: 23, name: 66),
    ]
    private static let lines = [(0, 1), (0, 2), (1, 2), (2, 4), (3, 4), (2, 5), (4, 5), (4, 6), (3, 6), (4, 7), (5, 7), (7, 8), (6, 8)]
    /// Seconds from one wave to the next.
    private static let pace = 2.2

    /// Most of the time the map is there before anybody would see this.
    @State private var isShown = false
    @State private var start = Date.now
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        SwiftUI.TimelineView(.animation(paused: reducesMotion || !isShown)) { time in
            Canvas { context, size in draw(context, size, reducesMotion ? nil : time.date.timeIntervalSince(start)) }
        }
        .frame(maxWidth: 560, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .opacity(isShown ? 1 : 0)
        .task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            start = .now
            withAnimation(reducesMotion ? nil : .easeOut(duration: 0.25)) { isShown = true }
        }
        .accessibilityElement()
        .accessibilityLabel("Karte wird vorbereitet")
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("people-map-loading")
    }

    /// From 0 to 1, how much of the wave is at this height right now.
    private func light(_ y: CGFloat, _ seconds: TimeInterval?) -> Double {
        guard let seconds else { return 0.4 }
        let wave = (seconds / Self.pace).truncatingRemainder(dividingBy: 1) * 1.6 - 0.3
        return exp(-pow((y - wave) / 0.16, 2))
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, _ seconds: TimeInterval?) {
        func point(_ dot: Dot) -> CGPoint { CGPoint(x: dot.x * size.width, y: dot.y * size.height) }
        for (one, other) in Self.lines.map({ (Self.dots[$0.0], Self.dots[$0.1]) }) {
            var path = Path()
            path.move(to: point(one))
            path.addLine(to: point(other))
            context.stroke(path, with: .color(Theme.muted.opacity(0.14 + 0.3 * light((one.y + other.y) / 2, seconds))), lineWidth: 1.5)
        }
        for dot in Self.dots {
            let (center, light) = (point(dot), light(dot.y, seconds))
            let radius = dot.radius * (seconds == nil ? 1 : 1 + 0.07 * light)
            let face = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            let name = Path(roundedRect: CGRect(x: center.x - dot.name / 2, y: center.y + dot.radius + 9, width: dot.name, height: 9), cornerRadius: 4.5)
            for shape in [face, name] {
                // Covers the lines behind it.
                context.fill(shape, with: .color(Theme.background))
                context.fill(shape, with: .color(Theme.muted.opacity(0.16 + 0.26 * light)))
            }
        }
    }
}
