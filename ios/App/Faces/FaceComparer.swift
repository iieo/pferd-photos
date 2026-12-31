import CoreGraphics
import CoreML

/// Turns an upright face into numbers. Faces of the same person get similar ones.
/// The model is only part of builds with `APP_FACE_MODEL = YES`, without it nothing about faces appears in the app.
nonisolated struct FaceComparer {
    /// Stored with every face. A new name leads to a new look at all photos.
    #if targetEnvironment(simulator)
    static let name = "sface-2021dec-frame-3"
    #else
    static let name = "sface-2021dec-vision-1"
    #endif
    static let file = Bundle.main.url(forResource: "FaceModel", withExtension: "mlmodelc")
    static var isAvailable: Bool { file != nil }

    private let model: MLModel

    init(_ file: URL) throws {
        let configuration = MLModelConfiguration()
        #if targetEnvironment(simulator)
        configuration.computeUnits = .cpuOnly
        #else
        configuration.computeUnits = .cpuAndNeuralEngine
        #endif
        model = try MLModel(contentsOf: file, configuration: configuration)
    }

    /// Of length 1, so the product of two of them says how similar they are.
    func numbers(for face: CGImage) throws -> [Float] {
        let input = try MLFeatureValue(cgImage: face, pixelsWide: FaceFinder.side, pixelsHigh: FaceFinder.side, pixelFormatType: kCVPixelFormatType_32BGRA)
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["face": input]))
        guard let array = output.featureValue(for: "print")?.multiArrayValue else { throw CocoaError(.featureUnsupported) }
        let numbers = array.withUnsafeBufferPointer(ofType: Float.self) { Array($0) }
        let length = numbers.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length.isFinite, length > 0 else { throw CocoaError(.featureUnsupported) }
        return numbers.map { $0 / length }
    }
}
