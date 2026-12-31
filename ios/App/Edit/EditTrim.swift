import AVFoundation
import SwiftUI

enum EditTime {
    static func duration(of url: URL) async throws -> Double { try await AVURLAsset(url: url).load(.duration).seconds }
    static func text(_ seconds: Double) -> String { Duration.seconds(max(0, seconds)).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1))) }
}

/// Beginning and end of a film on a strip of its pictures.
struct TrimControls: View {
    let model: EditModel
    let show: (String) -> Void
    /// Each has its place from the start.
    @State private var pictures = [UIImage?](repeating: nil, count: 10)
    @State private var now = 0.0
    @State private var isPlaying = false
    @State private var isSavingPicture = false
    @State private var unlockedCopy: UnlockedCopy?
    @State private var watch: Any?

    private var range: ClosedRange<Double> { EditVideo.range(model.recipe.film, of: model.duration) }

    var body: some View {
        VStack(spacing: 10) {
            Text("\(EditTime.text(range.lowerBound)) bis \(EditTime.text(range.upperBound)), Länge \(EditTime.text(range.upperBound - range.lowerBound))")
                .font(.brand(15)).monospacedDigit().foregroundStyle(Theme.muted).multilineTextAlignment(.center).padding(.horizontal, 24)
                .accessibilityIdentifier("edit-length")
            TrimStrip(pictures: pictures, duration: model.duration, range: range, now: now, seek: seek) { start, end, isFinal in
                pause()
                model.change(isFinal: isFinal) {
                    if let start { $0.film.start = start <= 0 ? nil : start }
                    if let end { $0.film.end = end >= model.duration ? nil : end }
                }
                seek(start ?? end ?? now)
            }
            .padding(.horizontal, 24)
            EditRow {
                EditChoice(title: isPlaying ? "Anhalten" : "Abspielen", icon: isPlaying ? "pause.fill" : "play.fill", id: "edit-play") { if isPlaying { pause() } else { play() } }
                EditChoice(title: model.recipe.film.isMuted ? "Ton aus" : "Ton an", icon: model.recipe.film.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", isChanged: model.recipe.film.isMuted, id: "edit-mute") { model.change { $0.film.isMuted.toggle() } }
                EditChoice(title: "Bild sichern", icon: "photo.badge.plus", id: "edit-still", action: askForPicture).disabled(isSavingPicture).opacity(isSavingPicture ? 0.5 : 1)
            }
        }
        .asksForUnlockedCopy($unlockedCopy)
        .task { await loadPictures() }
        .onAppear {
            now = model.player?.currentTime().seconds ?? 0
            watch = model.player?.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { time in
                MainActor.assumeIsolated {
                    if isPlaying { now = time.seconds }
                    if isPlaying, time.seconds >= range.upperBound - 0.02 { pause() }
                }
            }
        }
        .onDisappear {
            pause()
            if let watch { model.player?.removeTimeObserver(watch) }
            watch = nil
        }
    }

    private func play() {
        if now >= range.upperBound - 0.1 || now < range.lowerBound { seek(range.lowerBound) }
        isPlaying = true
        model.player?.play()
    }

    private func pause() {
        guard isPlaying else { return }
        isPlaying = false
        model.player?.pause()
    }

    private func seek(_ seconds: Double) {
        now = seconds
        model.player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 6000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func askForPicture() {
        pause()
        if model.item.isLocked { unlockedCopy = UnlockedCopy(count: 1, save: savePicture) } else { savePicture() }
    }

    private func savePicture() {
        isSavingPicture = true
        Task {
            if await model.savePicture(at: now) { show(String(localized: "Bild in Fotos gesichert")) }
            isSavingPicture = false
        }
    }

    private func loadPictures() async {
        guard pictures.contains(nil), let source = model.source else { return }
        let asset = AVURLAsset(url: source.url)
        let count = pictures.count
        for index in pictures.indices where pictures[index] == nil {
            guard !Task.isCancelled else { return }
            if let picture = try? await EditVideo.picture(of: asset, at: model.duration * (Double(index) + 0.5) / Double(count), pixels: 160, isExact: false) { pictures[index] = UIImage(cgImage: picture) }
        }
    }
}

private struct TrimStrip: View {
    let pictures: [UIImage?]
    let duration: Double
    let range: ClosedRange<Double>
    let now: Double
    let seek: (Double) -> Void
    let change: (_ start: Double?, _ end: Double?, _ isFinal: Bool) -> Void
    @State private var from: Double?

    private static let handle: CGFloat = 20

    var body: some View {
        GeometryReader { space in
            let width = max(1, space.size.width - Self.handle * 2)
            let left = place(range.lowerBound, width), right = place(range.upperBound, width)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(pictures.indices, id: \.self) { index in
                        Color.clear.overlay { if let picture = pictures[index] { Image(uiImage: picture).resizable().scaledToFill() } }.clipped()
                    }
                }
                .frame(width: width, height: space.size.height)
                .background(Theme.pale)
                .offset(x: Self.handle)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { seek(min(range.upperBound, max(range.lowerBound, ($0.location.x - Self.handle) / width * duration))) })
                .accessibilityElement()
                .accessibilityLabel("Stelle im Film")
                .accessibilityValue(EditTime.text(now))
                .accessibilityAdjustableAction { seek(min(range.upperBound, max(range.lowerBound, now + ($0 == .increment ? 0.5 : -0.5)))) }
                .accessibilityIdentifier("trim-place")
                Color.black.opacity(0.65).frame(width: max(0, left)).offset(x: Self.handle).allowsHitTesting(false)
                Color.black.opacity(0.65).frame(width: max(0, width - right)).offset(x: Self.handle + right).allowsHitTesting(false)
                Rectangle().strokeBorder(.white, lineWidth: 2).frame(width: right - left + Self.handle * 2).offset(x: left).allowsHitTesting(false)
                Rectangle().fill(.white).frame(width: 2).shadow(color: .black, radius: 1).offset(x: Self.handle + place(min(range.upperBound, max(range.lowerBound, now)), width) - 1).allowsHitTesting(false)
                grip("chevron.compact.left", "Anfang", range.lowerBound, "trim-start", width) { change($0, nil, $1) }.offset(x: left)
                grip("chevron.compact.right", "Ende", range.upperBound, "trim-end", width) { change(nil, $0, $1) }.offset(x: right + Self.handle)
            }
        }
        .frame(height: 56)
        .clipShape(.rect(cornerRadius: 8))
        .environment(\.layoutDirection, .leftToRight)
    }

    private func place(_ seconds: Double, _ width: CGFloat) -> CGFloat { duration > 0 ? seconds / duration * width : 0 }

    private func grip(_ icon: String, _ name: LocalizedStringKey, _ value: Double, _ id: String, _ width: CGFloat, _ set: @escaping (Double, Bool) -> Void) -> some View {
        func inside(_ seconds: Double) -> Double {
            id == "trim-start" ? min(max(0, seconds), max(0, range.upperBound - EditVideo.shortest)) : max(min(duration, seconds), min(duration, range.lowerBound + EditVideo.shortest))
        }
        return Rectangle().fill(.white).frame(width: Self.handle)
            .overlay { Image(systemName: icon).font(.system(size: 20, weight: .bold)).foregroundStyle(.black) }
            .contentShape(.rect.inset(by: -12))
            .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged {
                    if from == nil { from = value }
                    set(inside((from ?? value) + $0.translation.width / width * duration), false)
                }
                .onEnded {
                    set(inside((from ?? value) + $0.translation.width / width * duration), true)
                    from = nil
                })
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(EditTime.text(value))
            .accessibilityAdjustableAction { set(inside(value + ($0 == .increment ? 0.5 : -0.5)), true) }
            .accessibilityIdentifier(id)
    }
}
