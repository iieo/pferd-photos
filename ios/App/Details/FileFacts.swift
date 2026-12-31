import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// What a photo or film says about itself. All of it was written by other devices and people, so nothing is taken as it comes.
nonisolated struct FileFacts: Sendable, Equatable {
    var name: String?
    var format: String?
    var bytes: Int64?
    var width = 0
    var height = 0

    var make: String?
    var model: String?
    var lens: String?
    var aperture: Double?
    /// In seconds.
    var exposure: Double?
    var iso: Double?
    /// In millimeters.
    var focal: Double?
    var focal35: Double?
    var bias: Double?
    var hasFlashed: Bool?
    /// Degrees from north.
    var direction: Double?

    var profile: String?
    var depth: Int?
    var isHDR = false

    var seconds: Double?
    var frameRate: Double?
    var codec: String?
    /// In bits per second.
    var bitRate: Double?
    var sound: String?

    var software: String?
    var author: String?
    var copyright: String?
    var caption: String?
    /// The time zone the photo was taken in.
    var offsetMinutes: Int?

    // MARK: Photos

    mutating func read(_ properties: [CFString: Any]) {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        func first(_ value: Any?) -> Any? { (value as? [Any])?.first ?? value }

        make = Clean.text(tiff[kCGImagePropertyTIFFMake])
        model = Clean.text(tiff[kCGImagePropertyTIFFModel])
        lens = Clean.text(exif[kCGImagePropertyExifLensModel])
        aperture = Clean.number(exif[kCGImagePropertyExifFNumber], in: 0.5...128)
        exposure = Clean.number(exif[kCGImagePropertyExifExposureTime], in: 0.000001...86400)
        iso = Clean.number(first(exif[kCGImagePropertyExifISOSpeedRatings]), in: 1...10_000_000)
        focal = Clean.number(exif[kCGImagePropertyExifFocalLength], in: 0.5...5000)
        focal35 = Clean.number(exif[kCGImagePropertyExifFocalLenIn35mmFilm], in: 1...10000)
        bias = Clean.number(exif[kCGImagePropertyExifExposureBiasValue], in: -20...20)
        // The first bit says whether it fired, the sixth that there is none.
        hasFlashed = Clean.number(exif[kCGImagePropertyExifFlash], in: 0...255).map(Int.init).flatMap { $0 & 32 == 0 ? $0 & 1 == 1 : nil }
        direction = Clean.number(gps[kCGImagePropertyGPSImgDirection], in: 0...360)

        profile = Clean.text(properties[kCGImagePropertyProfileName])
        depth = Clean.number(properties[kCGImagePropertyDepth], in: 1...64).map(Int.init)
        if let profile, profile.contains("PQ") || profile.contains("HLG") { isHDR = true }

        software = Clean.text(tiff[kCGImagePropertyTIFFSoftware])
        author = Clean.text(tiff[kCGImagePropertyTIFFArtist]) ?? Clean.text(first(iptc[kCGImagePropertyIPTCByline]))
        copyright = Clean.text(tiff[kCGImagePropertyTIFFCopyright]) ?? Clean.text(iptc[kCGImagePropertyIPTCCopyrightNotice])
        caption = Clean.caption(iptc[kCGImagePropertyIPTCCaptionAbstract]) ?? Clean.caption(tiff[kCGImagePropertyTIFFImageDescription])
        offsetMinutes = Clean.offset(exif[kCGImagePropertyExifOffsetTimeOriginal]) ?? Clean.offset(exif[kCGImagePropertyExifOffsetTime])
    }

    /// Reads only the beginning of the file and never decodes the picture.
    mutating func read(pictureAt url: URL) {
        size(of: url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return }
        if let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }) { format = Self.format(type) }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] { read(properties) }
        if !isHDR {
            isHDR = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap].contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, $0) != nil }
        }
    }

    private mutating func size(of url: URL) {
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize { bytes = Int64(size) }
    }

    static func format(_ type: UTType) -> String? {
        let ending = Clean.text(type.preferredFilenameExtension?.uppercased(), limit: 8)
        if type.conforms(to: .rawImage) { return ending.map { "RAW (\($0))" } ?? "RAW" }
        if type.conforms(to: .jpeg) { return "JPEG" }
        if type.conforms(to: .heif), ending != "HEIC" { return "HEIF" }
        return switch ending {
        case "QT": "MOV"
        case "TIF": "TIFF"
        default: ending
        }
    }

    // MARK: Films

    mutating func read(film: AVAsset) async {
        if let url = (film as? AVURLAsset)?.url {
            size(of: url)
            if let type = UTType(filenameExtension: url.pathExtension) { format = Self.format(type) }
        }
        seconds = (try? await film.load(.duration)).flatMap { Clean.number($0.seconds, in: 0...10_000_000) }
        if let track = try? await film.loadTracks(withMediaType: .video).first {
            if let (rate, bits, kinds) = try? await track.load(.nominalFrameRate, .estimatedDataRate, .formatDescriptions) {
                frameRate = Clean.number(Double(rate), in: 0.1...10000)
                bitRate = Clean.number(Double(bits), in: 1...100_000_000_000)
                codec = kinds.first.map { Self.codec($0.mediaSubType.rawValue) }
            }
            isHDR = (try? await track.load(.mediaCharacteristics).contains(.containsHDRVideo)) ?? false
        }
        if let track = try? await film.loadTracks(withMediaType: .audio).first, let kind = try? await track.load(.formatDescriptions).first {
            var parts = [Self.codec(kind.mediaSubType.rawValue)]
            if let format = kind.audioStreamBasicDescription {
                if let channels = Self.channels(Int(format.mChannelsPerFrame)) { parts.append(channels) }
                if let rate = Clean.number(format.mSampleRate, in: 1000...10_000_000) { parts.append("\((rate / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz") }
            }
            sound = parts.joined(separator: ", ")
        }
        guard let notes = try? await film.load(.metadata) else { return }
        func note(_ identifiers: AVMetadataIdentifier...) async -> String? {
            for identifier in identifiers {
                guard let item = AVMetadataItem.metadataItems(from: notes, filteredByIdentifier: identifier).first else { continue }
                if let text = Clean.text(try? await item.load(.stringValue)) { return text }
            }
            return nil
        }
        make = await note(.quickTimeMetadataMake, .commonIdentifierMake)
        model = await note(.quickTimeMetadataModel, .commonIdentifierModel)
        software = await note(.quickTimeMetadataSoftware, .commonIdentifierSoftware)
        author = await note(.quickTimeMetadataAuthor, .quickTimeMetadataArtist, .commonIdentifierArtist)
        copyright = await note(.quickTimeMetadataCopyright, .commonIdentifierCopyrights)
        caption = await note(.quickTimeMetadataDescription, .commonIdentifierDescription)
        // Written like 2026-06-14T11:42:00+0200, the common date has already lost its zone.
        offsetMinutes = await note(.quickTimeMetadataCreationDate).flatMap { $0.contains("T") ? Clean.offset(String($0.suffix($0.hasSuffix("Z") ? 1 : $0.dropLast(3).hasSuffix(":") ? 6 : 5))) : nil }
    }

    static func channels(_ count: Int) -> String? {
        switch count {
        case 1: "Mono"
        case 2: "Stereo"
        case 3...64: String(localized: "\(count) Kanäle")
        default: nil
        }
    }

    /// The four letters every codec is known by.
    static func codec(_ code: UInt32) -> String {
        let letters = String(String.UnicodeScalarView([24, 16, 8, 0].map { Unicode.Scalar(UInt8((code >> $0) & 0xFF)) }))
        return switch letters {
        case "hvc1", "hev1": "HEVC"
        case "dvh1", "dvhe": "HEVC (Dolby Vision)"
        case "avc1", "avc3": "H.264"
        case "av01": "AV1"
        case "vp09": "VP9"
        case "ap4h", "ap4x": "ProRes 4444"
        case "apch": "ProRes 422 HQ"
        case "apcn": "ProRes 422"
        case "apcs": "ProRes 422 LT"
        case "apco": "ProRes 422 Proxy"
        case "aprn", "aprh": "ProRes RAW"
        case "jpeg", "mjpa": "Motion JPEG"
        case "mp4v": "MPEG-4"
        case "aac ", "mp4a": "AAC"
        case "lpcm": "PCM"
        case "alac": "Apple Lossless"
        case "ac-3": "Dolby Digital"
        case "ec-3": "Dolby Digital Plus"
        case "apac": "Apple Spatial Audio"
        case "samr", "sawb": "AMR"
        default: Clean.text(letters) ?? "?"
        }
    }
}

/// Values out of files can be anything.
nonisolated enum Clean {
    static func text(_ value: Any?, limit: Int = 120) -> String? {
        guard let text = value as? String else { return nil }
        // Marks for the writing direction could turn the words around them.
        let kept = text.unicodeScalars.prefix(limit * 4).map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned, .privateUse: " "
            default: [0x200E, 0x200F, 0xFEFF, 0x061C].contains(scalar.value) || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) ? " " : scalar
            }
        }
        let words = String(String.UnicodeScalarView(kept)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > limit ? words.prefix(limit).trimmingCharacters(in: .whitespaces) + "…" : words
    }

    /// Cameras fill this in by themselves.
    private static let empty = ["olympus digital camera", "sony dsc", "minolta digital camera", "samsung", "digital camera", "default", "untitled", "screenshot"]

    static func caption(_ value: Any?) -> String? {
        guard let text = text(value, limit: 500), !empty.contains(text.lowercased()), !text.uppercased().hasPrefix("DCIM\\") else { return nil }
        return text
    }

    static func number(_ value: Any?, in range: ClosedRange<Double>) -> Double? {
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite, range.contains(number) else { return nil }
        return number
    }

    /// "+02:00", "-0330" or "Z" in minutes.
    static func offset(_ value: Any?) -> Int? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)) else { return nil }
        if text == "Z" { return 0 }
        guard let match = text.wholeMatch(of: /([+-])([0-9]{2}):?([0-9]{2})/), let hours = Int(match.2), let minutes = Int(match.3), hours <= 14, minutes < 60 else { return nil }
        return (match.1 == "-" ? -1 : 1) * (hours * 60 + minutes)
    }
}
