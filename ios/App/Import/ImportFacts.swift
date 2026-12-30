import AVFoundation
import CoreLocation
import ImageIO

/// Date, place and Live Photo sign from inside a file, for what the JSON does not say.
nonisolated struct ImportFacts: Sendable {
    var date: Date?
    var place: Sidecar.Place?
    /// The same in both halves of a Live Photo.
    var pair: String?

    @concurrent
    static func read(_ url: URL, _ kind: ImportKind) async -> ImportFacts {
        kind == .photo ? picture(url) : await video(url)
    }

    private static func picture(_ url: URL) -> ImportFacts {
        var facts = ImportFacts()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let fields = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any] else { return facts }
        let exif = fields[kCGImagePropertyExifDictionary] as? [CFString: Any]
        if let text = (exif?[kCGImagePropertyExifDateTimeOriginal] ?? exif?[kCGImagePropertyExifDateTimeDigitized]) as? String {
            facts.date = date(text, offset: ((exif?[kCGImagePropertyExifOffsetTimeOriginal] ?? exif?[kCGImagePropertyExifOffsetTime]) as? String).flatMap(AssetExport.offset))
        }
        if let gps = fields[kCGImagePropertyGPSDictionary] as? [CFString: Any], let latitude = gps[kCGImagePropertyGPSLatitude] as? Double, let longitude = gps[kCGImagePropertyGPSLongitude] as? Double {
            facts.place = place(gps[kCGImagePropertyGPSLatitudeRef] as? String == "S" ? -latitude : latitude, gps[kCGImagePropertyGPSLongitudeRef] as? String == "W" ? -longitude : longitude)
        }
        facts.pair = (fields[kCGImagePropertyMakerAppleDictionary] as? [String: Any])?["17"] as? String
        return facts
    }

    static func date(_ exif: String, offset: Int32?) -> Date? {
        let numbers = exif.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard numbers.count >= 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let offset, let zone = TimeZone(secondsFromGMT: Int(offset) * 60) { calendar.timeZone = zone }
        let parts = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2], hour: numbers[3], minute: numbers[4], second: numbers[5])
        return numbers[0] > 1800 && parts.isValidDate(in: calendar) ? calendar.date(from: parts) : nil
    }

    private static func place(_ latitude: Double, _ longitude: Double) -> Sidecar.Place? {
        abs(latitude) <= 90 && abs(longitude) <= 180 && (latitude != 0 || longitude != 0) ? Sidecar.Place(latitude: latitude, longitude: longitude) : nil
    }

    private static func video(_ url: URL) async -> ImportFacts {
        var facts = ImportFacts()
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.metadata) else { return facts }
        func text(_ id: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: id).first else { return nil }
            return try? await item.load(.stringValue)
        }
        facts.pair = await text(.quickTimeMetadataContentIdentifier)
        if let item = try? await asset.load(.creationDate), let date = try? await item.load(.dateValue), date.timeIntervalSince1970 > 0 { facts.date = date }
        if let text = await text(.quickTimeMetadataLocationISO6709), let match = text.firstMatch(of: /^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)/), let latitude = Double(match.1), let longitude = Double(match.2) {
            facts.place = place(latitude, longitude)
        }
        return facts
    }
}
