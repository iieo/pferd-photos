import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Copies photos and videos without anything that says where they were taken, and checks the result.
/// Works with lists of what may stay, so an unknown field is dropped and not passed on.
nonisolated enum LocationRemoval {
    // MARK: Images

    static func cleanImage(_ source: URL, to target: URL) throws {
        guard let data = try? Data(contentsOf: source, options: .mappedIfSafe) else { throw LibraryError.exportFailed }
        guard let image = CGImageSourceCreateWithData((onlyPicture(data) ?? data) as CFData, nil), let type = CGImageSourceGetType(image), CGImageSourceGetCount(image) > 0 else {
            throw LibraryError.exportFailed
        }
        let attempts: [() -> Bool] = [
            { copyWithoutRecompressing(image, type: type, to: target) },
            { encodeAgain(image, type: type, to: target) },
        ]
        for attempt in attempts {
            try? FileManager.default.removeItem(at: target)
            if attempt(), isClean(image: target) { return }
        }
        try? FileManager.default.removeItem(at: target)
        // Formats that cannot be written, such as WebP, are fine when there is nothing to remove.
        guard isClean(image: source) else { throw LibraryError.locationNotRemovable }
        try FileManager.default.copyItem(at: source, to: target)
    }

    /// Only for the camera formats. Copied PNG and TIFF files keep their old fields, partly as unreferenced bytes.
    private static func copyWithoutRecompressing(_ image: CGImageSource, type: CFString, to target: URL) -> Bool {
        guard [UTType.jpeg, .heic, .heif].contains(where: { $0.identifier == type as String }),
              let destination = CGImageDestinationCreateWithURL(target as CFURL, type, CGImageSourceGetCount(image), nil) else { return false }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: allowedMetadata(of: image), kCGImageMetadataShouldExcludeGPS: true]
        return CGImageDestinationCopyImageSource(destination, image, options as CFDictionary, nil)
    }

    /// Drawing the picture into a new file leaves nothing behind.
    private static func encodeAgain(_ image: CGImageSource, type: CFString, to target: URL) -> Bool {
        guard CGImageSourceGetCount(image) == 1,
              let picture = CGImageSourceCreateImageAtIndex(image, 0, nil),
              let destination = CGImageDestinationCreateWithURL(target as CFURL, type, 1, nil) else { return false }
        let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyOrientation: properties?[kCGImagePropertyOrientation] ?? 1,
        ]
        CGImageDestinationAddImageAndMetadata(destination, picture, allowedMetadata(of: image), options as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    private static func allowedMetadata(of image: CGImageSource) -> CGMutableImageMetadata {
        let allowed = CGImageMetadataCreateMutable()
        for (path, tag) in tags(of: image, at: CGImageSourceGetPrimaryImageIndex(image)) where isAllowed(path) {
            CGImageMetadataSetTagWithPath(allowed, nil, path as CFString, tag)
        }
        return allowed
    }

    private static func tags(of image: CGImageSource, at index: Int) -> [(path: String, tag: CGImageMetadataTag)] {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(image, index, nil),
              let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] else { return [] }
        return tags.compactMap { tag in
            guard let prefix = CGImageMetadataTagCopyPrefix(tag), let name = CGImageMetadataTagCopyName(tag) else { return nil }
            return ("\(prefix):\(name)", tag)
        }
    }

    /// How the picture was taken and is displayed. Free text stays out, it can name a place.
    private static func isAllowed(_ path: String) -> Bool {
        let parts = path.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return false }
        let name = parts[1]
        return switch parts[0] {
        case "exif": !name.hasPrefix("GPS") && !["UserComment", "MakerNote", "RelatedSoundFile"].contains(name)
        case "tiff": !["ImageDescription", "HostComputer", "DocumentName"].contains(name)
        case "exifEX", "aux": name.hasPrefix("Lens") || ["PhotographicSensitivity", "SensitivityType", "RecommendedExposureIndex", "Flash", "FlashCompensation"].contains(name)
        case "xmp": ["CreateDate", "ModifyDate", "MetadataDate", "CreatorTool", "Rating"].contains(name)
        case "photoshop": ["DateCreated", "DateTimeOriginal", "ColorMode", "ICCProfile"].contains(name)
        case "HDRGainMap", "hdrgm", "HDRToneMap": true
        default: false
        }
    }

    static func isClean(image url: URL) -> Bool {
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        for index in 0..<CGImageSourceGetCount(image) {
            // "iio" are remarks of the reader about the file, not fields inside it.
            guard tags(of: image, at: index).allSatisfy({ isAllowed($0.path) || $0.path.hasPrefix("iio:") }),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, index, nil) as? [CFString: Any],
                  properties[kCGImagePropertyGPSDictionary] == nil,
                  !properties.keys.contains(where: { ($0 as String).localizedCaseInsensitiveContains("maker") }) else { return false }
            let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
            guard Set(iptc.keys).isSubset(of: [
                kCGImagePropertyIPTCDateCreated, kCGImagePropertyIPTCTimeCreated, kCGImagePropertyIPTCDigitalCreationDate, kCGImagePropertyIPTCDigitalCreationTime,
                kCGImagePropertyIPTCByline, kCGImagePropertyIPTCCopyrightNotice, kCGImagePropertyIPTCStarRating,
            ]) else { return false }
        }
        // Motion photos carry a whole film behind the picture, which can tell the place in ways of its own.
        if isJPEG(data) { guard let end = endOfJPEG(data), end == data.count else { return false } }
        return !containsLocationBytes(data) && !containsFilm(data)
    }

    // MARK: JPEG

    private static func isJPEG(_ data: Data) -> Bool { data.starts(with: [0xFF, 0xD8]) }

    /// Without what is appended, such as films, second pictures and the directory that points to them.
    private static func onlyPicture(_ data: Data) -> Data? {
        guard isJPEG(data) else { return nil }
        var directories: [Range<Int>] = []
        guard let end = endOfJPEG(data, onDirectory: { directories.append($0) }) else { return nil }
        var picture = Data(capacity: end)
        var start = 0
        for directory in directories {
            picture.append(data[data.startIndex + start..<data.startIndex + directory.lowerBound])
            start = directory.upperBound
        }
        picture.append(data[data.startIndex + start..<data.startIndex + end])
        return picture
    }

    /// The offset behind the end marker of the first picture. `nil` when the file is cut off or damaged.
    static func endOfJPEG(_ data: Data, onDirectory: (Range<Int>) -> Void = { _ in }) -> Int? {
        data.withUnsafeBytes { bytes in
            guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
            var at = 2
            while at + 1 < bytes.count {
                guard bytes[at] == 0xFF else { return nil }
                let marker = bytes[at + 1]
                switch marker {
                case 0xFF: at += 1
                case 0xD9: return at + 2
                case 0x01, 0xD0...0xD7: at += 2
                case 0x00, 0xD8: return nil
                default:
                    guard at + 4 <= bytes.count else { return nil }
                    let length = Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
                    guard length >= 2, at + 2 + length <= bytes.count else { return nil }
                    let next = at + 2 + length
                    if marker == 0xE2, bytes[(at + 4)..<next].starts(with: Array("MPF\0".utf8)) { onDirectory(at..<next) }
                    at = next
                    guard marker == 0xDA else { continue }
                    // Picture data: a marker only counts when neither a zero nor a restart follows.
                    while at + 1 < bytes.count, bytes[at] != 0xFF || bytes[at + 1] == 0 || (0xD0...0xD7).contains(bytes[at + 1]) { at += 1 }
                }
            }
            return nil
        }
    }

    // MARK: Videos

    /// Only picture and sound are taken over. Other tracks can hold a GPS log, as in action cameras and drones.
    static func cleanVideo(_ source: URL, to target: URL) async throws {
        let asset = AVURLAsset(url: source)
        let composition = AVMutableComposition()
        for type in [AVMediaType.video, .audio] {
            for track in try await asset.loadTracks(withMediaType: type) {
                let (isEnabled, range, transform) = try await track.load(.isEnabled, .timeRange, .preferredTransform)
                guard isEnabled else { continue }
                guard let copy = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw LibraryError.exportFailed }
                try copy.insertTimeRange(range, of: track, at: range.start)
                copy.preferredTransform = transform
            }
        }
        guard !composition.tracks.isEmpty, let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw LibraryError.exportFailed
        }
        let kept: Set<AVMetadataIdentifier> = [
            .commonIdentifierCreationDate, .quickTimeMetadataCreationDate, .quickTimeUserDataCreationDate,
            .quickTimeMetadataMake, .quickTimeMetadataModel, .quickTimeUserDataMake, .quickTimeUserDataModel,
        ]
        var metadata: [AVMetadataItem] = []
        for format in try await asset.load(.availableMetadataFormats) {
            metadata += try await asset.loadMetadata(for: format).filter { $0.identifier.map(kept.contains) == true }
        }
        session.metadata = metadata
        let isMP4 = UTType(filenameExtension: source.pathExtension)?.conforms(to: .mpeg4Movie) == true
        do {
            try await session.export(to: target, as: isMP4 ? .mp4 : .mov)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Passthrough refuses some formats. Without a checked copy the video stays here.
            try? FileManager.default.removeItem(at: target)
            throw LibraryError.locationNotRemovable
        }
        guard await isClean(video: target) else {
            try? FileManager.default.removeItem(at: target)
            throw LibraryError.locationNotRemovable
        }
    }

    static func isClean(video url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let (tracks, formats) = try? await asset.load(.tracks, .availableMetadataFormats),
              tracks.allSatisfy({ $0.mediaType == .video || $0.mediaType == .audio }) else { return false }
        for format in formats {
            guard let items = try? await asset.loadMetadata(for: format), !items.contains(where: namesLocation) else { return false }
        }
        for track in tracks {
            guard let items = try? await track.load(.metadata), !items.contains(where: namesLocation) else { return false }
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return !containsLocationBytes(data)
    }

    private static func namesLocation(_ item: AVMetadataItem) -> Bool {
        let name = item.identifier?.rawValue.lowercased() ?? ""
        return ["location", "gps", "xyz", "loci", "description", "comment", "title", "keywords"].contains { name.contains($0) }
    }

    // MARK: Raw bytes

    /// Finds what the system readers do not show: videos appended to a photo, second pictures with their own fields, leftovers.
    static func containsLocationBytes(_ data: Data) -> Bool {
        let names = ["GPSLatitude", "GPSLongitude", "GPSPosition", "Iptc4xmpExt:Location", "Iptc4xmpCore:Location", "photoshop:City", "photoshop:State", "photoshop:Country", "quicktime.location", "location.ISO6709"]
        return data.withUnsafeBytes { bytes in
            if names.contains(where: { first(Array($0.utf8), in: bytes) != nil }) { return true }
            // "©xyz", two bytes of length, two of language, then a coordinate such as +36.4618+025.3753/.
            let isCoordinate = all([0xA9, 0x78, 0x79, 0x7A], in: bytes).contains { start in
                bytes[min(start + 4, bytes.count)..<min(start + 12, bytes.count)].contains { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "-") }
            }
            return isCoordinate || hasLocationBox(bytes) || all(Array("Exif\0\0".utf8), in: bytes).contains { hasGPSDirectory(bytes, at: $0 + 6) }
        }
    }

    /// The place as 3GPP films store it: a box with its length in front and an empty version behind its name.
    private static func hasLocationBox(_ bytes: UnsafeRawBufferPointer) -> Bool {
        all(Array("loci".utf8), in: bytes).contains { start in
            guard let length = boxLength(bytes, before: start), start + 8 <= bytes.count else { return false }
            return (16...65536).contains(length) && bytes[start + 4..<start + 8].allSatisfy { $0 == 0 }
        }
    }

    /// A film somewhere in a picture. HEIC files begin with the same box, so the first bytes do not count.
    static func containsFilm(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            all(Array("ftyp".utf8), in: bytes).contains { start in
                guard start > 4, let length = boxLength(bytes, before: start), start + 8 <= bytes.count else { return false }
                return (16...1024).contains(length) && length.isMultiple(of: 4) && bytes[start + 4..<start + 8].allSatisfy { (0x20...0x7E).contains($0) }
            } || all(Array("moov".utf8), in: bytes).contains { start in
                guard let length = boxLength(bytes, before: start), start + 12 <= bytes.count else { return false }
                return length >= 16 && bytes[start + 8..<start + 12].elementsEqual(Array("mvhd".utf8))
            }
        }
    }

    private static func boxLength(_ bytes: UnsafeRawBufferPointer, before name: Int) -> Int? {
        name < 4 ? nil : bytes[name - 4..<name].reduce(0) { $0 << 8 | Int($1) }
    }

    private static func first(_ needle: [UInt8], in bytes: UnsafeRawBufferPointer, from start: Int = 0) -> Int? {
        guard let base = bytes.baseAddress, bytes.count - start >= needle.count,
              let hit = memmem(base + start, bytes.count - start, needle, needle.count) else { return nil }
        return UnsafeRawPointer(hit) - base
    }

    private static func all(_ needle: [UInt8], in bytes: UnsafeRawBufferPointer) -> [Int] {
        var hits: [Int] = []
        while let hit = first(needle, in: bytes, from: hits.last.map { $0 + 1 } ?? 0) { hits.append(hit) }
        return hits
    }

    /// Tag 0x8825 in the first directory of an Exif block points to the GPS fields.
    private static func hasGPSDirectory(_ bytes: UnsafeRawBufferPointer, at start: Int) -> Bool {
        guard start + 8 <= bytes.count else { return false }
        let isLittle = bytes[start] == 0x49 && bytes[start + 1] == 0x49
        guard isLittle || (bytes[start] == 0x4D && bytes[start + 1] == 0x4D) else { return false }
        func number(_ offset: Int, _ length: Int) -> Int? {
            guard offset >= 0, offset + length <= bytes.count else { return nil }
            let part = bytes[offset..<offset + length]
            return (isLittle ? Array(part.reversed()) : Array(part)).reduce(0) { $0 << 8 | Int($1) }
        }
        guard let directory = number(start + 4, 4), let count = number(start + directory, 2) else { return false }
        return (0..<count).contains { number(start + directory + 2 + $0 * 12, 2) == 0x8825 }
    }
}
