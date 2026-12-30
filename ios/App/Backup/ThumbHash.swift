import CoreGraphics
import Foundation

/// A few bytes that describe a blurred picture, in the published ThumbHash format so that every
/// app can read them. Written for opaque pictures, transparency is painted on white first.
nonisolated enum ThumbHash {
    private static let side = 32

    static func encode(_ image: CGImage) -> Data? {
        let longest = Double(max(image.width, image.height))
        let width = max(1, Int((100 * Double(image.width) / longest).rounded()))
        let height = max(1, Int((100 * Double(image.height) / longest).rounded()))
        guard let pixels = pixels(of: image, width: width, height: height) else { return nil }

        var light: [Double] = [], yellowBlue: [Double] = [], redGreen: [Double] = []
        for start in stride(from: 0, to: pixels.count, by: 4) {
            let (r, g, b) = (Double(pixels[start]) / 255, Double(pixels[start + 1]) / 255, Double(pixels[start + 2]) / 255)
            light.append((r + g + b) / 3)
            yellowBlue.append((r + g) / 2 - b)
            redGreen.append(r - g)
        }
        let isLandscape = width > height
        let lx = max(1, Int((7 * Double(width) / Double(max(width, height))).rounded()))
        let ly = max(1, Int((7 * Double(height) / Double(max(width, height))).rounded()))
        let l = transform(light, width, height, max(3, lx), max(3, ly))
        let p = transform(yellowBlue, width, height, 3, 3)
        let q = transform(redGreen, width, height, 3, 3)

        let first = Int((63 * l.dc).rounded()) | Int((31.5 + 31.5 * p.dc).rounded()) << 6
            | Int((31.5 + 31.5 * q.dc).rounded()) << 12 | Int((31 * l.scale).rounded()) << 18
        let second = (isLandscape ? ly : lx) | Int((63 * p.scale).rounded()) << 3
            | Int((63 * q.scale).rounded()) << 9 | (isLandscape ? 1 : 0) << 15
        let waves = l.ac + p.ac + q.ac
        var bytes = [first & 255, first >> 8 & 255, first >> 16, second & 255, second >> 8].map { UInt8($0) }
        bytes += [UInt8](repeating: 0, count: (waves.count + 1) / 2)
        for (index, wave) in waves.enumerated() {
            bytes[5 + index / 2] |= UInt8((15 * wave).rounded()) << (index % 2 * 4)
        }
        return Data(bytes)
    }

    static func decode(_ hash: Data, ratio: Double) -> CGImage? {
        let bytes = [UInt8](hash)
        guard bytes.count >= 5, ratio.isFinite, ratio > 0 else { return nil }
        let first = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16
        let second = Int(bytes[3]) | Int(bytes[4]) << 8
        guard first >> 23 == 0 else { return nil }
        let isLandscape = second >> 15 == 1
        let lx = max(3, isLandscape ? 7 : second & 7), ly = max(3, isLandscape ? second & 7 : 7)
        var position = 0
        func waves(_ nx: Int, _ ny: Int, _ scale: Double) -> [Double] {
            frequencies(nx, ny).map { _ in
                let byte = 5 + position / 2
                let value = byte < bytes.count ? bytes[byte] >> (position % 2 * 4) & 15 : 7
                position += 1
                return (Double(value) / 7.5 - 1) * scale
            }
        }
        let l = waves(lx, ly, Double(first >> 18 & 31) / 31)
        let p = waves(3, 3, Double(second >> 3 & 63) / 63 * 1.25)
        let q = waves(3, 3, Double(second >> 9 & 63) / 63 * 1.25)
        let (lightWaves, colorWaves) = (frequencies(lx, ly), frequencies(3, 3))
        let width = max(1, min(side, Int((Double(side) * min(1, ratio)).rounded())))
        let height = max(1, min(side, Int((Double(side) * min(1, 1 / ratio)).rounded())))
        let dc = (Double(first & 63) / 63, Double(first >> 6 & 63) / 31.5 - 1, Double(first >> 12 & 63) / 31.5 - 1)

        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                func sum(_ start: Double, _ factors: [Double], _ list: [(x: Int, y: Int)]) -> Double {
                    var result = start
                    for (factor, wave) in zip(factors, list) {
                        result += factor * cosine(wave.x, x, width) * cosine(wave.y, y, height) * 2
                    }
                    return result
                }
                let light = sum(dc.0, l, lightWaves), yellow = sum(dc.1, p, colorWaves), red = sum(dc.2, q, colorWaves)
                let b = light - 2 / 3 * yellow
                let r = (3 * light - b + red) / 2
                for (offset, value) in [r, r - red, b].enumerated() {
                    pixels[(y * width + x) * 4 + offset] = UInt8(max(0, min(255, (value * 255).rounded())))
                }
            }
        }
        return context(&pixels, width, height)?.makeImage()
    }

    private static func frequencies(_ nx: Int, _ ny: Int) -> [(x: Int, y: Int)] {
        (0..<ny).flatMap { y in ((y == 0 ? 1 : 0)..<nx).prefix { $0 * ny < nx * (ny - y) }.map { (x: $0, y: y) } }
    }

    private static func cosine(_ wave: Int, _ position: Int, _ size: Int) -> Double {
        cos(.pi / Double(size) * Double(wave) * (Double(position) + 0.5))
    }

    private static func transform(_ channel: [Double], _ width: Int, _ height: Int, _ nx: Int, _ ny: Int) -> (dc: Double, ac: [Double], scale: Double) {
        func strength(_ wave: (x: Int, y: Int)) -> Double {
            let columns = (0..<width).map { cosine(wave.x, $0, width) }
            var sum = 0.0
            for y in 0..<height {
                let row = cosine(wave.y, y, height)
                for x in 0..<width { sum += channel[x + y * width] * columns[x] * row }
            }
            return sum / Double(width * height)
        }
        let waves = frequencies(nx, ny).map(strength)
        let scale = waves.map(abs).max() ?? 0
        return (strength((0, 0)), scale > 0 ? waves.map { 0.5 + 0.5 / scale * $0 } : waves.map { _ in 0 }, scale)
    }

    private static func pixels(of image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        guard let context = context(&pixels, width, height) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        return Array(UnsafeRawBufferPointer(start: data, count: pixels.count))
    }

    /// Holds a copy of the pixels, so that it stays valid on its own.
    private static func context(_ pixels: inout [UInt8], _ width: Int, _ height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let target = context.data else { return nil }
        pixels.withUnsafeBytes { target.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return context
    }
}
