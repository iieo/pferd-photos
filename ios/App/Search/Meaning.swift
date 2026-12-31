import CoreML
import CoreGraphics
import Vision

/// Turns pictures and text into numbers of the same kind: a picture and its description get similar ones, in German and English.
/// The models are only part of builds with `APP_MEANING_MODEL = YES`, without them the search looks for words as before.
nonisolated enum Meaning {
    /// Stored with the numbers. A new name leads to a new look at all photos.
    static let name = "siglip2-b16-224-1"
    static let width = 768
    static let side = 224
    /// How similar the best photo has to be to count as found. Below that only the closest few are shown, and only when nothing else fits. Measured, see README.md.
    static let least: Float = 0.105
    /// What is shown with it, as a part of its similarity.
    static let share: Float = 0.75

    static let pictures = Bundle.main.url(forResource: "MeaningPictures", withExtension: "mlmodelc")
    static let texts = Bundle.main.url(forResource: "MeaningTexts", withExtension: "mlmodelc")
    static let words = Bundle.main.url(forResource: "MeaningWords", withExtension: "txt")
    static var isAvailable: Bool { pictures != nil && texts != nil && words != nil }

    fileprivate static func load(_ file: URL, on units: MLComputeUnits) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try MLModel(contentsOf: file, configuration: configuration)
    }

    fileprivate static func numbers(_ output: MLFeatureProvider) throws -> [Float] {
        guard let array = output.featureValue(for: "meaning")?.multiArrayValue, array.count == width else { throw CocoaError(.featureUnsupported) }
        let numbers = array.withUnsafeBufferPointer(ofType: Float.self) { Array($0) }
        let length = numbers.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length.isFinite, length > 0 else { throw CocoaError(.featureUnsupported) }
        return numbers.map { $0 / length }
    }
}

nonisolated struct PictureMeaning {
    private let model: MLModel

    init(_ file: URL) throws {
        #if targetEnvironment(simulator)
        model = try Meaning.load(file, on: .cpuOnly)
        #else
        model = try Meaning.load(file, on: .cpuAndNeuralEngine)
        #endif
    }

    /// Of length 1. The whole picture counts, it is squeezed into a square as in the training.
    func numbers(for image: CGImage) throws -> [Float] {
        let input = try MLFeatureValue(cgImage: image, pixelsWide: Meaning.side, pixelsHigh: Meaning.side, pixelFormatType: kCVPixelFormatType_32BGRA, options: [.cropAndScale: VNImageCropAndScaleOption.scaleFill.rawValue])
        return try Meaning.numbers(model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["picture": input])))
    }
}

/// What somebody searches for as numbers. The model is only in memory while somebody searches.
actor TextMeaning {
    static let shared = TextMeaning()

    private var loaded: (model: MLModel, tokens: MeaningTokens)?
    private var recent: [(text: String, numbers: [Float])] = []
    private var release: Task<Void, Never>?

    /// Of length 1.
    func numbers(for text: String) throws -> [Float]? {
        guard let file = Meaning.texts, let words = Meaning.words, text.contains(where: \.isLetter) else { return nil }
        if let known = recent.first(where: { $0.text == text }) { return known.numbers }
        release?.cancel()
        release = Task {
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { loaded = nil }
        }
        // The Neural Engine needs seconds to get ready, too long for somebody who waits for one short text.
        let (model, tokens) = try loaded ?? (Meaning.load(file, on: .cpuOnly), MeaningTokens(words))
        loaded = (model, tokens)
        let input = MLShapedArray<Int32>(scalars: tokens.numbers(for: text), shape: [1, MeaningTokens.length])
        let numbers = try Meaning.numbers(model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["text": MLMultiArray(input)])))
        recent.append((text, numbers))
        if recent.count > 8 { recent.removeFirst() }
        return numbers
    }
}
