import UIKit
import VisionKit

/// Text, links, numbers and codes in an open photo. Everything is recognized on this device.
final class TextInPicture: NSObject, ImageAnalysisInteractionDelegate {
    private static let analyzer = ImageAnalyzer()
    private let view: UIImageView
    private lazy var interaction = ImageAnalysisInteraction(self)
    private var task: Task<Void, Never>?
    private(set) var text = ""

    static var isAvailable: Bool { ImageAnalyzer.isSupported }

    init(_ view: UIImageView) { self.view = view }

    isolated deinit { task?.cancel() }

    /// Waits a moment, so that turning pages stays quick.
    func look(onText: @escaping () -> Void) {
        guard Self.isAvailable, task == nil, interaction.analysis == nil, let image = view.image else { return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let analysis = try? await Self.analyzer.analyze(image, configuration: ImageAnalyzer.Configuration([.text, .machineReadableCode]))
            guard !Task.isCancelled, let self else { return }
            task = nil
            guard let analysis, analysis.hasResults(for: [.text, .machineReadableCode]) else { return }
            text = analysis.transcript
            interaction.preferredInteractionTypes = .automaticTextOnly
            interaction.analysis = analysis
            view.isUserInteractionEnabled = true
            if interaction.view == nil { view.addInteraction(interaction) }
            onText()
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        interaction.resetTextSelection()
        interaction.selectableItemsHighlighted = false
    }

    /// The tap belongs to the text and must not hide the buttons around the photo.
    func takesTap(at point: CGPoint) -> Bool {
        guard interaction.analysis != nil else { return false }
        return interaction.hasActiveTextSelection || interaction.selectableItemsHighlighted && interaction.hasInteractiveItem(at: point) || interaction.hasSupplementaryInterface(at: point)
    }

    var isSelecting: Bool { interaction.analysis != nil && interaction.hasActiveTextSelection }

    func contentsRect(for interaction: ImageAnalysisInteraction) -> CGRect {
        guard let size = view.image?.size, size.width > 0, size.height > 0, view.bounds.width > 0, view.bounds.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let scale = min(view.bounds.width / size.width, view.bounds.height / size.height)
        let (width, height) = (size.width * scale / view.bounds.width, size.height * scale / view.bounds.height)
        return CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }
}
