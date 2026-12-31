import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Something cut out of a photo.
nonisolated struct SubjectCut: @unchecked Sendable {
    /// Transparent around the subject.
    let image: CGImage
    /// Where it was, from 0 to 1 and from the top left.
    let area: CGRect
}

/// Which part of a photo belongs to which subject, coarser than the photo itself.
nonisolated struct SubjectMap: Sendable {
    let width: Int
    let height: Int
    /// 0 is the background.
    let labels: [UInt8]

    init?(width: Int, height: Int, labels: [UInt8]) {
        guard width > 0, height > 0, labels.count == width * height else { return nil }
        (self.width, self.height, self.labels) = (width, height, labels)
    }

    /// A finger covers more than a point, so what is close counts too.
    func subject(at point: CGPoint) -> UInt8? {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        let (x, y) = (min(width - 1, Int(point.x * CGFloat(width))), min(height - 1, Int(point.y * CGFloat(height))))
        let reach = max(1, max(width, height) / 40)
        var best: (label: UInt8, distance: Int)?
        for row in max(0, y - reach)...min(height - 1, y + reach) {
            for column in max(0, x - reach)...min(width - 1, x + reach) {
                let label = labels[row * width + column]
                let distance = (row - y) * (row - y) + (column - x) * (column - x)
                if label != 0, distance <= reach * reach, distance < best?.distance ?? .max { best = (label, distance) }
            }
        }
        return best?.label
    }

    /// With a little room, because the fine edge can lie outside of the coarse one.
    func area(of wanted: Set<UInt8>) -> CGRect? {
        var (left, top, right, bottom) = (width, height, -1, -1)
        for row in 0..<height {
            for column in 0..<width where wanted.contains(labels[row * width + column]) {
                (left, right, top, bottom) = (min(left, column), max(right, column), min(top, row), max(bottom, row))
            }
        }
        guard right >= 0 else { return nil }
        let room = 3
        (left, top, right, bottom) = (max(0, left - room), max(0, top - room), min(width, right + 1 + room), min(height, bottom + 1 + room))
        return CGRect(x: CGFloat(left) / CGFloat(width), y: CGFloat(top) / CGFloat(height), width: CGFloat(right - left) / CGFloat(width), height: CGFloat(bottom - top) / CGFloat(height))
    }
}

/// Finds the subjects of one photo, only on this device. Looks once and remembers it for the next cut.
actor SubjectFinder {
    private let image: CGImage
    private var found: (handler: VNImageRequestHandler, observation: VNInstanceMaskObservation, map: SubjectMap)?
    private var isEmpty = false
    /// Made again for every cut it would cost more than the cut itself.
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// `image` must be upright.
    init(_ image: CGImage) { self.image = image }

    /// `nil` when there is nothing, or this device cannot do it.
    func cut(at point: CGPoint) async -> SubjectCut? {
        guard await look(), let found, let label = found.map.subject(at: point) else { return nil }
        return cut([label])
    }

    func cutAll() async -> SubjectCut? {
        guard await look(), let found else { return nil }
        return cut(Set(found.observation.allInstances.compactMap(UInt8.init(exactly:))))
    }

    private func look() async -> Bool {
        if found != nil { return true }
        guard !isEmpty, !Task.isCancelled else { return false }
        nonisolated(unsafe) let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        return await withTaskCancellationHandler {
            guard (try? handler.perform([request])) != nil else { return false }
            guard let observation = request.results?.first, let map = Self.map(observation.instanceMask) else {
                isEmpty = true
                return false
            }
            found = (handler, observation, map)
            return true
        } onCancel: {
            request.cancel()
        }
    }

    private func cut(_ labels: Set<UInt8>) -> SubjectCut? {
        guard !Task.isCancelled, let found, !labels.isEmpty, let area = found.map.area(of: labels) else { return nil }
        guard let pixels = try? found.observation.generateMaskedImage(ofInstances: IndexSet(labels.map(Int.init)), from: found.handler, croppedToInstancesExtent: false), !Task.isCancelled else { return nil }
        let whole = CIImage(cvPixelBuffer: pixels)
        let size = whole.extent.size
        let rect = CGRect(x: area.minX * size.width, y: (1 - area.maxY) * size.height, width: area.width * size.width, height: area.height * size.height).integral.intersection(whole.extent)
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard !rect.isEmpty, let cut = Self.context.createCGImage(whole, from: rect, format: .RGBA8, colorSpace: space) else { return nil }
        return SubjectCut(image: cut, area: CGRect(x: rect.minX / size.width, y: 1 - rect.maxY / size.height, width: rect.width / size.width, height: rect.height / size.height))
    }

    private static func map(_ mask: CVPixelBuffer) -> SubjectMap? {
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8, CVPixelBufferLockBaseAddress(mask, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let start = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let (width, height, stride) = (CVPixelBufferGetWidth(mask), CVPixelBufferGetHeight(mask), CVPixelBufferGetBytesPerRow(mask))
        var labels: [UInt8] = []
        labels.reserveCapacity(width * height)
        for row in 0..<height { labels.append(contentsOf: UnsafeRawBufferPointer(start: start + row * stride, count: width)) }
        return SubjectMap(width: width, height: height, labels: labels)
    }
}

/// A picture that carries nothing but its pixels and what is needed to show their colors.
nonisolated enum PlainPNG {
    @concurrent
    static func data(_ image: CGImage) async -> Data? {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return plain(data as Data)
    }

    private static let kept: Set<String> = ["IHDR", "PLTE", "IDAT", "IEND", "tRNS", "sRGB", "iCCP", "gAMA", "cHRM", "cICP", "sBIT"]

    /// `nil` when it is not a complete PNG.
    static func plain(_ data: Data) -> Data? {
        let data = Data(data)
        guard data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else { return nil }
        var result = data.prefix(8), place = 8
        while place + 12 <= data.count {
            let length = data[place..<place + 4].reduce(0) { $0 << 8 | Int($1) }
            let end = place + 12 + length
            guard end <= data.count else { return nil }
            let kind = String(decoding: data[place + 4..<place + 8], as: UTF8.self)
            if kept.contains(kind) { result.append(data[place..<end]) }
            if kind == "IEND" { return result }
            place = end
        }
        return nil
    }
}
