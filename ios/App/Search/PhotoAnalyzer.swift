import CoreGraphics
import CoreML
import Vision

/// Looks at one picture with the models that are part of iOS. Nothing leaves the device.
nonisolated enum PhotoAnalyzer {
    /// The models for motifs and similarity answer the same for every picture in the simulator, so their answers are not used there.
    #if targetEnvironment(simulator)
    static let seesMotifs = false
    #else
    static let seesMotifs = true
    #endif

    struct Look {
        var motifs: [String] = []
        /// How pleasing the picture is, to choose the one that stands for similar ones.
        var score: Float?
        var blur: Float = -1
        var hasCode = false
        /// Equal for equal pictures, close for similar ones.
        var hash: UInt64
        fileprivate var print: VNFeaturePrintObservation?
    }

    static func look(at image: CGImage) throws -> Look {
        guard let hash = differenceHash(image) else { throw CocoaError(.fileReadCorruptFile) }
        var look = Look(hash: hash)
        look.blur = Sharpness.blur(of: image) ?? -1
        look.hasCode = hasCode(in: image)
        guard seesMotifs else { return look }
        let motifs = VNClassifyImageRequest(), print = VNGenerateImageFeaturePrintRequest(), score = VNCalculateImageAestheticsScoresRequest()
        try VNImageRequestHandler(cgImage: image).perform([motifs, print, score])
        look.motifs = (motifs.results ?? []).filter { $0.hasMinimumRecall(0.01, forPrecision: 0.8) }.map(\.identifier)
        look.print = print.results?.first
        look.score = score.results?.first?.overallScore
        return look
    }

    /// Measured with real pictures: shots of the same scene differ by 0.1 to 0.3, other scenes by 0.55 and more.
    static func isSimilar(_ one: Look, _ other: Look) -> Bool {
        guard let print = one.print, let otherPrint = other.print else { return (one.hash ^ other.hash).nonzeroBitCount <= 10 }
        var distance: Float = 0
        guard (try? print.computeDistance(&distance, to: otherPrint)) != nil else { return false }
        return distance < 0.4
    }

    static func text(in image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["de-DE", "en-US"]
        request.usesLanguageCorrection = true
        try prepare(request)
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence >= 0.3 }.map(\.string).joined(separator: " ")
    }

    /// Only whether there is a QR code or the similar one on tickets. What it says is not stored.
    static func hasCode(in image: CGImage) -> Bool {
        let request = VNDetectBarcodesRequest()
        #if targetEnvironment(simulator)
        // The newer ones cannot run there.
        request.revision = 1
        request.symbologies = [.qr, .aztec]
        #else
        request.symbologies = [.qr, .microQR, .aztec]
        #endif
        guard (try? prepare(request)) != nil, (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return false }
        return request.results?.isEmpty == false
    }

    private static func prepare(_ request: VNRequest) throws {
        #if targetEnvironment(simulator)
        for (stage, devices) in try request.supportedComputeStageDevices {
            for device in devices { if case .cpu = device { request.setComputeDevice(device, for: stage) } }
        }
        #endif
    }

    /// Motifs that usually come with text. These pictures are read at once, all others later.
    static let motifsWithText: Set<String> = [
        "document", "printed_page", "handwriting", "receipt", "screenshot", "sign", "street_sign", "book", "newspaper", "magazine", "map", "ticket", "coupon", "credit_card",
        "passport", "envelope", "calendar", "whiteboard", "chalkboard", "flipchart", "sticky_note", "billboards", "banner", "license_plate", "diagram", "chart", "gift_card", "storefront", "medicine", "checkbook",
    ]

    /// Compares each of 8 x 8 areas with its neighbour to the right.
    private static func differenceHash(_ image: CGImage) -> UInt64? {
        var pixels = [UInt8](repeating: 0, count: 72)
        let isDrawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard isDrawn else { return nil }
        var hash: UInt64 = 0
        for row in 0..<8 { for column in 0..<8 { hash = hash << 1 | (pixels[row * 9 + column] > pixels[row * 9 + column + 1] ? 1 : 0) } }
        return hash
    }
}
