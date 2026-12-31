import CoreGraphics

/// How blurred a picture is at its sharpest place. A portrait with a soft background has a sharp face and is not blurred.
nonisolated enum Sharpness {
    /// From here on nothing in the picture is sharp. Of 40 real photos none was above 0.35, clearly blurred copies of them were above 0.55.
    static let blurred: Float = 0.55
    private static let side = 512
    private static let smallest = 400
    private static let tiles = 8
    /// Mean step between neighbours in gray values. Below that there is nothing in the tile that could be sharp, such as sky or fog.
    private static let neededContrast: Float = 1.2
    private static let neededTiles = 6

    /// From 0, sharp, to 1, blurred. `nil` when the picture shows too little to tell.
    ///
    /// A sharp picture changes a lot when it is blurred once more, a blurred one hardly does.
    static func blur(of image: CGImage) -> Float? {
        let longest = max(image.width, image.height)
        // Smaller ones are often only the preview of a photo in iCloud. Enlarging would look like blur.
        guard longest >= smallest else { return nil }
        let scale = min(1, Double(side) / Double(longest))
        let (width, height) = (Int(Double(image.width) * scale), Int(Double(image.height) * scale))
        guard width >= side / 4, height >= side / 4, let gray = gray(image, width, height) else { return nil }
        var values: [Float] = []
        for row in 0..<tiles {
            for column in 0..<tiles {
                let area = (x: column * width / tiles..<(column + 1) * width / tiles, y: row * height / tiles..<(row + 1) * height / tiles)
                if let value = blur(gray, width, height, area) { values.append(value) }
            }
        }
        guard values.count >= neededTiles else { return nil }
        // The second sharpest place, a single one can be a speck or the edge of a frame.
        return values.sorted()[1]
    }

    private static func gray(_ image: CGImage, _ width: Int, _ height: Int) -> [Float]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let isDrawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return isDrawn ? pixels.map(Float.init) : nil
    }

    /// In the direction that is less blurred: a moving subject leaves its lines sharp along the way, and in doubt a picture is fine.
    private static func blur(_ gray: [Float], _ width: Int, _ height: Int, _ area: (x: Range<Int>, y: Range<Int>)) -> Float? {
        let reach = 4
        var results: [Float] = []
        for (step, isAcross) in [(1, true), (width, false)] {
            var before: Float = 0, lost: Float = 0, count: Float = 0
            for y in area.y where isAcross || y > reach && y < height - reach {
                for x in area.x where !isAcross || x > reach && x < width - reach {
                    let index = y * width + x
                    let change = abs(gray[index] - gray[index - step])
                    // The mean of nine neighbours moves by the difference of its two ends.
                    let changeAfter = abs(gray[index + reach * step] - gray[index - (reach + 1) * step]) / Float(2 * reach + 1)
                    before += change
                    lost += max(0, change - changeAfter)
                    count += 1
                }
            }
            guard count > 0, before / count >= neededContrast else { continue }
            results.append(1 - lost / before)
        }
        return results.min()
    }
}
