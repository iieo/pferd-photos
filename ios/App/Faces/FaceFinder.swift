import CoreGraphics
import Vision

/// Finds faces with the models that are part of iOS and turns each one upright for the comparison.
nonisolated enum FaceFinder {
    /// Side of the picture the comparison expects.
    static let side = 112

    struct Finding {
        /// Shares of the picture, measured from its upper left corner.
        var area: CGRect
        /// How well the face can be seen, from 0 to 1, by Apple's measure.
        var quality: Float
        /// Degrees to the side, 0 looks into the camera.
        var turn: Double
        /// Smaller side of the face in pixels of the looked at picture.
        var pixels: Double
        /// Upright and centred.
        var picture: CGImage
    }

    static func faces(in image: CGImage) throws -> [Finding] {
        let handler = VNImageRequestHandler(cgImage: image)
        let rectangles = VNDetectFaceRectanglesRequest()
        useProcessorInSimulator(rectangles)
        try handler.perform([rectangles])
        guard let found = rectangles.results, !found.isEmpty else { return [] }
        let size = CGSize(width: image.width, height: image.height)
        #if targetEnvironment(simulator)
        // There, Vision finds the frame of a face but puts eyes and mouth in the wrong places and rates every face the same.
        return found.compactMap { finding($0, points(framedBy: $0, in: size), quality: 0.5, image) }
        #else
        let landmarks = VNDetectFaceLandmarksRequest(), quality = VNDetectFaceCaptureQualityRequest()
        landmarks.inputFaceObservations = found
        quality.inputFaceObservations = found
        try handler.perform([landmarks, quality])
        let qualities = Dictionary((quality.results ?? []).map { ($0.uuid, $0.faceCaptureQuality ?? 0) }) { $1 }
        return (landmarks.results ?? []).compactMap { face in points(of: face, in: size).flatMap { finding(face, $0, quality: qualities[face.uuid] ?? 0, image) } }
        #endif
    }

    private static func finding(_ face: VNFaceObservation, _ points: [CGPoint], quality: Float, _ image: CGImage) -> Finding? {
        let box = face.boundingBox
        let area = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard area.width > 0, area.height > 0, let picture = upright(image, points) else { return nil }
        return Finding(
            area: area, quality: quality, turn: abs(face.yaw?.doubleValue ?? 0) * 180 / .pi,
            pixels: min(area.width * CGFloat(image.width), area.height * CGFloat(image.height)), picture: picture)
    }

    #if targetEnvironment(simulator)
    /// Where eyes and corners of the mouth usually are in the frame, measured with the right points on a Mac.
    private static func points(framedBy face: VNFaceObservation, in size: CGSize) -> [CGPoint] {
        let box = VNImageRectForNormalizedRect(face.boundingBox, Int(size.width), Int(size.height)), roll = face.roll?.doubleValue ?? 0
        return [(-0.18, 0.23), (0.2, 0.22), (-0.14, -0.18), (0.17, -0.18)].map { (x: Double, y: Double) in
            CGPoint(x: box.midX + box.width * (x * cos(roll) - y * sin(roll)), y: box.midY + box.height * (x * sin(roll) + y * cos(roll)))
        }
    }
    #endif

    private static func useProcessorInSimulator(_ request: VNRequest) {
        #if targetEnvironment(simulator)
        for (stage, devices) in (try? request.supportedComputeStageDevices) ?? [:] {
            for device in devices { if case .cpu = device { request.setComputeDevice(device, for: stage) } }
        }
        #endif
    }

    // MARK: Turning upright

    /// Both eyes and both corners of the mouth, left and right as they appear in an upright picture. Measured from the lower left corner.
    private static func points(of face: VNFaceObservation, in size: CGSize) -> [CGPoint]? {
        guard let landmarks = face.landmarks,
              let one = (landmarks.leftPupil ?? landmarks.leftEye)?.pointsInImage(imageSize: size), !one.isEmpty,
              let other = (landmarks.rightPupil ?? landmarks.rightEye)?.pointsInImage(imageSize: size), !other.isEmpty,
              let lips = landmarks.outerLips?.pointsInImage(imageSize: size), lips.count > 2 else { return nil }
        var (left, right) = (middle(one), middle(other))
        let mouth = middle(lips)
        // The mouth is below the eyes. Otherwise left and right are swapped, for example in a picture upside down.
        if (right.x - left.x) * (mouth.y - left.y) - (right.y - left.y) * (mouth.x - left.x) > 0 { swap(&left, &right) }
        let along = CGPoint(x: right.x - left.x, y: right.y - left.y)
        guard hypot(along.x, along.y) > 4 else { return nil }
        let sorted = lips.sorted { $0.x * along.x + $0.y * along.y < $1.x * along.x + $1.y * along.y }
        return [left, right, sorted[0], sorted[sorted.count - 1]]
    }

    private static func middle(_ points: [CGPoint]) -> CGPoint {
        CGPoint(x: points.reduce(0) { $0 + $1.x } / Double(points.count), y: points.reduce(0) { $0 + $1.y } / Double(points.count))
    }

    /// Where eyes and corners of the mouth have to be, measured from the upper left corner of 112 x 112 pixels.
    private static let places = [CGPoint(x: 38.3, y: 51.7), CGPoint(x: 73.5, y: 51.5), CGPoint(x: 41.5, y: 92.4), CGPoint(x: 70.7, y: 92.2)]

    /// The turn, size and shift that bring the points closest to their places, by least squares.
    static func alignment(_ points: [CGPoint]) -> CGAffineTransform? {
        let targets = places.map { CGPoint(x: $0.x, y: Double(side) - $0.y) }
        let (from, to) = (middle(points), middle(targets))
        var (a, b, spread) = (0.0, 0.0, 0.0)
        for (point, target) in zip(points, targets) {
            let (x, y, u, v) = (point.x - from.x, point.y - from.y, target.x - to.x, target.y - to.y)
            a += x * u + y * v
            b += x * v - y * u
            spread += x * x + y * y
        }
        guard spread > 0, a * a + b * b > 0 else { return nil }
        (a, b) = (a / spread, b / spread)
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: to.x - a * from.x + b * from.y, ty: to.y - b * from.x - a * from.y)
    }

    private static func upright(_ image: CGImage, _ points: [CGPoint]) -> CGImage? {
        guard let transform = alignment(points),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
