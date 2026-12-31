import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// One slider. All go from -1 or 0 to 1.
nonisolated enum EditControl: String, Codable, CodingKeyRepresentable, CaseIterable, Sendable, Identifiable {
    case exposure, highlights, shadows, contrast, brightness, blackPoint, saturation, vibrance, warmth, tint, sharpness, clarity, noise, vignette, mono

    var id: String { rawValue }

    var range: ClosedRange<Double> {
        switch self {
        case .sharpness, .clarity, .noise, .vignette, .mono: 0...1
        default: -1...1
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .exposure: "Belichtung"
        case .highlights: "Lichter"
        case .shadows: "Tiefen"
        case .contrast: "Kontrast"
        case .brightness: "Helligkeit"
        case .blackPoint: "Schwarzpunkt"
        case .saturation: "Sättigung"
        case .vibrance: "Dynamik"
        case .warmth: "Wärme"
        case .tint: "Tönung"
        case .sharpness: "Schärfe"
        case .clarity: "Klarheit"
        case .noise: "Rauschen mindern"
        case .vignette: "Vignette"
        case .mono: "Schwarzweiß"
        }
    }

    var icon: String {
        switch self {
        case .exposure: "plusminus.circle"
        case .highlights: "circle.tophalf.filled"
        case .shadows: "circle.bottomhalf.filled"
        case .contrast: "circle.lefthalf.filled"
        case .brightness: "sun.max"
        case .blackPoint: "circle.fill"
        case .saturation: "drop.fill"
        case .vibrance: "drop.halffull"
        case .warmth: "thermometer.medium"
        case .tint: "swatchpalette"
        case .sharpness: "triangle"
        case .clarity: "aqi.medium"
        case .noise: "circle.dotted"
        case .vignette: "smallcircle.filled.circle"
        case .mono: "circle.righthalf.filled"
        }
    }
}

nonisolated struct EditLook: Codable, Equatable, Sendable {
    struct Auto: Codable, Equatable, Sendable {
        var strength: Double
        /// Found for this one picture, so that every frame of a film and every later rendering looks the same.
        var values: [EditControl: Double]
    }

    var auto: Auto?
    private(set) var values: [EditControl: Double] = [:]

    var isEmpty: Bool { self == EditLook() }

    subscript(control: EditControl) -> Double {
        get { values[control] ?? 0 }
        set { values[control] = newValue == 0 ? nil : min(control.range.upperBound, max(control.range.lowerBound, newValue)) }
    }

    /// With what the automatic adds.
    func total(_ control: EditControl) -> Double {
        let sum = self[control] + (auto.map { $0.strength * ($0.values[control] ?? 0) } ?? 0)
        return min(control.range.upperBound, max(control.range.lowerBound, sum))
    }

    // MARK: The tone curve

    /// Brightness as it is stored, from 0 to 1. Always rises, so that nothing turns into its negative.
    func tone(_ value: Double) -> Double {
        var x = value
        let black = total(.blackPoint)
        x = black >= 0 ? max(0, x - black * 0.2) / (1 - black * 0.2) : x * (1 + black * 0.15) - black * 0.15
        x = pow(x, pow(2, -total(.brightness) * 0.8))
        x += 0.9 * total(.shadows) * x * pow(1 - x, 3)
        x += 0.9 * total(.highlights) * (1 - x) * pow(x, 3)
        let contrast = total(.contrast) + total(.mono) * 0.15
        x += contrast >= 0 ? min(1, contrast) * 0.8 * (x * x * (3 - 2 * x) - x) : contrast * 0.4 * (x - 0.5)
        return min(1, max(0, x))
    }

    private var changesTone: Bool { [EditControl.blackPoint, .brightness, .shadows, .highlights, .contrast, .mono].contains { total($0) != 0 } }

    // MARK: Core Image

    /// Everything but the vignette, which belongs to the finished frame. Sizes depend on the picture, so a small preview looks like the result.
    func apply(to image: CIImage) -> CIImage {
        let area = image.extent
        let side = max(area.width, area.height)
        var image = image
        if total(.noise) > 0 {
            let filter = CIFilter.noiseReduction()
            filter.inputImage = image
            filter.noiseLevel = Float(total(.noise) * 0.06)
            filter.sharpness = 0.3
            image = filter.outputImage ?? image
        }
        if total(.exposure) != 0 { image = Self.exposed(image, total(.exposure)) }
        if total(.warmth) != 0 || total(.tint) != 0 {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = image
            filter.neutral = CIVector(x: 6500 + total(.warmth) * 2200, y: total(.tint) * 60)
            filter.targetNeutral = CIVector(x: 6500, y: 0)
            image = filter.outputImage ?? image
        }
        if changesTone {
            let filter = CIFilter.colorCurves()
            filter.inputImage = image
            filter.curvesDomain = CIVector(x: 0, y: 1)
            filter.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
            let steps = 256
            let curve = (0..<steps).flatMap { step in [Float](repeating: Float(tone(Double(step) / Double(steps - 1))), count: 3) }
            filter.curvesData = curve.withUnsafeBytes { Data($0) }
            image = filter.outputImage ?? image
        }
        if total(.vibrance) != 0 {
            let filter = CIFilter.vibrance()
            filter.inputImage = image
            filter.amount = Float(total(.vibrance))
            image = filter.outputImage ?? image
        }
        let saturation = (1 + total(.saturation)) * (1 - total(.mono))
        if saturation != 1 {
            let filter = CIFilter.colorControls()
            filter.inputImage = image
            filter.saturation = Float(saturation)
            image = filter.outputImage ?? image
        }
        if total(.clarity) > 0 {
            let filter = CIFilter.unsharpMask()
            filter.inputImage = image.clampedToExtent()
            filter.radius = Float(side * 0.012)
            filter.intensity = Float(total(.clarity) * 0.6)
            image = filter.outputImage ?? image
        }
        if total(.sharpness) > 0 {
            let filter = CIFilter.sharpenLuminance()
            filter.inputImage = image.clampedToExtent()
            filter.radius = Float(max(0.5, side / 2400))
            filter.sharpness = Float(total(.sharpness) * 1.2)
            image = filter.outputImage ?? image
        }
        return image.cropped(to: area)
    }

    static func exposed(_ image: CIImage, _ value: Double) -> CIImage {
        let filter = CIFilter.exposureAdjust()
        filter.inputImage = image
        filter.ev = Float(value * 2)
        return filter.outputImage ?? image
    }

    func vignetted(_ image: CIImage) -> CIImage {
        guard total(.vignette) > 0 else { return image }
        let area = image.extent
        let filter = CIFilter.vignetteEffect()
        filter.inputImage = image
        filter.center = CGPoint(x: area.midX, y: area.midY)
        filter.radius = Float(hypot(area.width, area.height) / 2)
        filter.intensity = Float(total(.vignette))
        filter.falloff = 0.5
        return filter.outputImage?.cropped(to: area) ?? image
    }
}

/// Finds out what a picture lacks.
nonisolated enum EditAuto {
    struct Picture: Sendable {
        /// How many of the pixels have this brightness, from black to white. Any length, adds up to 1.
        var brightness: [Double]
        /// Average distance between the strongest and the weakest color of a pixel.
        var color: Double

        func brightness(below share: Double) -> Double {
            var sum = 0.0
            for (index, part) in brightness.enumerated() {
                sum += part
                if sum >= share { return Double(index) / Double(max(1, brightness.count - 1)) }
            }
            return 1
        }
    }

    static func values(for picture: Picture) -> [EditControl: Double] {
        let (dark, middle, light) = (picture.brightness(below: 0.01), picture.brightness(below: 0.5), picture.brightness(below: 0.99))
        var values: [EditControl: Double] = [:]
        // Half of the way only: a night or snow is meant to look like that.
        let wanted = log2(pow(0.46, 2.2) / pow(max(0.05, middle), 2.2)) * 0.35
        let room = log2(1 / pow(max(0.2, light), 2.2)) + 0.3
        values[.exposure] = min(max(-0.5, wanted), max(0, room), 0.9) / 2
        values[.blackPoint] = min(0.6, max(0, dark - 0.01) * 4)
        values[.contrast] = min(0.3, max(0, 0.75 - (light - dark)) * 0.8)
        values[.shadows] = picture.brightness(below: 0.2) < 0.15 ? 0.3 : 0
        values[.highlights] = light > 0.97 ? -0.25 : 0
        values[.vibrance] = picture.color < 0.02 ? 0 : max(0.05, min(0.3, 0.35 - picture.color))
        return values.filter { abs($0.value) >= 0.01 }
    }

    static func measure(_ image: CIImage, in context: CIContext) -> Picture {
        let side = 160.0
        let scale = min(1, side / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        let area = CGRect(x: 0, y: 0, width: max(1, (image.extent.width * scale).rounded(.down)), height: max(1, (image.extent.height * scale).rounded(.down)))
        var bytes = [UInt8](repeating: 0, count: Int(area.width) * Int(area.height) * 4)
        let row = Int(area.width) * 4
        bytes.withUnsafeMutableBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            context.render(small, toBitmap: start, rowBytes: row, bounds: area, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        var brightness = [Double](repeating: 0, count: 256)
        var color = 0.0
        let count = Double(bytes.count / 4)
        for at in stride(from: 0, to: bytes.count, by: 4) {
            let (red, green, blue) = (Double(bytes[at]), Double(bytes[at + 1]), Double(bytes[at + 2]))
            brightness[Int(0.299 * red + 0.587 * green + 0.114 * blue)] += 1 / count
            color += (max(red, green, blue) - min(red, green, blue)) / 255 / count
        }
        return Picture(brightness: brightness, color: color)
    }
}
