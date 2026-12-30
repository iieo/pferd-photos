import AVFoundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PhotosApp

struct LocationRemovalTests {
    private let folder: URL

    init() throws {
        folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // MARK: Images

    private let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 36.4, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 25.4, kCGImagePropertyGPSLongitudeRef: "E"]

    private func picture() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        return try #require(context.makeImage())
    }

    /// A picture that names the place in every way the system can write.
    private func write(_ type: UTType, gps: [CFString: Any]?, words: Bool = true) throws -> URL {
        let url = folder.appending(path: "source")
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:06:14 11:42:00"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "iPhone 17"],
        ]
        properties[kCGImagePropertyGPSDictionary] = gps
        if words {
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: "2026:06:14 11:42:00", kCGImagePropertyExifUserComment: "Oia-Kommentar"]
            properties[kCGImagePropertyIPTCDictionary] = [
                kCGImagePropertyIPTCCity: "Oia-Stadt", kCGImagePropertyIPTCSubLocation: "Oia-Teil", kCGImagePropertyIPTCCountryPrimaryLocationName: "Oia-Land",
                kCGImagePropertyIPTCCaptionAbstract: "Oia-Text",
            ]
        }
        CGImageDestinationAddImage(writer, try picture(), properties as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        return url
    }

    private func contains(_ text: String, _ url: URL) throws -> Bool {
        try Data(contentsOf: url).range(of: Data(text.utf8)) != nil
    }

    private func properties(_ url: URL) throws -> [CFString: Any] {
        let reader = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(reader, 0, nil) as? [CFString: Any])
    }

    @Test(arguments: [UTType.jpeg, .heic, .png, .tiff])
    func removesEveryFieldThatNamesThePlace(type: UTType) throws {
        let source = try write(type, gps: gps)
        #expect(!LocationRemoval.isClean(image: source))
        #expect(try contains("Oia-", source))

        let target = folder.appending(path: "target")
        try LocationRemoval.cleanImage(source, to: target)
        #expect(LocationRemoval.isClean(image: target))
        for text in ["Oia-", "GPSLatitude", "photoshop:City"] { #expect(try !contains(text, target), "\(text)") }

        let kept = try properties(target)
        #expect(kept[kCGImagePropertyGPSDictionary] == nil)
        #expect(kept[kCGImagePropertyPixelWidth] as? Int == 64)
        #expect(kept[kCGImagePropertyOrientation] as? Int == 6)
        #expect((kept[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:06:14 11:42:00")
        #expect((kept[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String == "iPhone 17")
    }

    /// Camera makers store undocumented blocks, some with the place in plain text.
    @Test func removesMakerNotes() throws {
        let source = try write(.jpeg, gps: nil, words: false)
        let note = Array("Apple iOS\0\0\u{1}MM\0\u{1}\0\u{1}\0\u{2}\0\0\0\u{0c}\0\0\0\u{1a}SANTORINI\0\0\0".utf8)
        // Exif with a single directory that only holds the maker note.
        var exif: [UInt8] = Array("Exif\0\0MM\0*".utf8) + [0, 0, 0, 8, 0, 1, 0x87, 0x69, 0, 4, 0, 0, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0]
        exif += [0, 1, 0x92, 0x7C, 0, 7, 0, 0, 0, UInt8(note.count), 0, 0, 0, 44, 0, 0, 0, 0] + note
        let plain = try Data(contentsOf: source)
        let segment = [0xFF, 0xE1, 0, UInt8(exif.count + 2)] + exif
        try (Data([0xFF, 0xD8]) + Data(segment) + plain.dropFirst(2)).write(to: source)
        #expect(try contains("SANTORINI", source))

        let target = folder.appending(path: "target")
        try LocationRemoval.cleanImage(source, to: target)
        #expect(try !contains("SANTORINI", target))
    }

    /// Motion photos carry a whole video behind the picture.
    @Test func removesTheLocationOfAnAppendedVideo() throws {
        let source = try write(.jpeg, gps: nil, words: false)
        try (Data(contentsOf: source) + Data([0, 0, 0, 24]) + Data("ftypmp42".utf8) + Data([0xA9]) + Data("xyz\0\u{12}\u{15}\u{47}+36.4618+025.3753/".utf8)).write(to: source)
        #expect(!LocationRemoval.isClean(image: source))
        let target = folder.appending(path: "target")
        try LocationRemoval.cleanImage(source, to: target)
        #expect(try !contains("+36.4618", target))
    }

    private func box(_ name: String, _ content: Data) -> Data {
        withUnsafeBytes(of: UInt32(content.count + 8).bigEndian) { Data($0) } + Data(name.utf8) + content
    }

    /// The place as 3GPP films store it, in numbers and not in text.
    private var place: Data { box("loci", Data([0, 0, 0, 0, 0x15, 0xC7]) + Data("Oia\0\0".utf8) + Data([0, 0x19, 0x60, 0, 0, 0x24, 0x76, 0, 0, 0, 0, 0]) + Data("earth\0\0".utf8)) }

    @Test(arguments: [UTType.jpeg, .heic, .png]) func removesAFilmBehindThePicture(type: UTType) async throws {
        let source = try write(type, gps: nil, words: false)
        let picture = try Data(contentsOf: source)
        let film = try await ImportSamples.video(pair: nil)
        let target = folder.appending(path: "target")
        for appended in [film, film + box("udta", place), place, box("mpvd", film)] {
            try (picture + appended).write(to: source)
            #expect(!LocationRemoval.isClean(image: source))
            try LocationRemoval.cleanImage(source, to: target)
            let clean = try Data(contentsOf: target)
            #expect(!LocationRemoval.containsFilm(clean) && !LocationRemoval.containsLocationBytes(clean))
            if type == .jpeg { #expect(LocationRemoval.endOfJPEG(clean) == clean.count) }
            #expect(try properties(target)[kCGImagePropertyPixelWidth] as? Int == 64)
        }
        // Whatever else is behind the end of a JPEG goes as well.
        guard type == .jpeg else { return }
        try (picture + Data("SEFT 48.1 11.6".utf8)).write(to: source)
        #expect(!LocationRemoval.isClean(image: source))
        try LocationRemoval.cleanImage(source, to: target)
        #expect(try !contains("SEFT", target))
        try picture.prefix(picture.count - 40).write(to: source)
        #expect(LocationRemoval.endOfJPEG(try Data(contentsOf: source)) == nil && !LocationRemoval.isClean(image: source))
    }

    @Test func refusesAFormatItCannotClean() throws {
        let source = folder.appending(path: "source.gif")
        let writer = try #require(CGImageDestinationCreateWithURL(source as CFURL, UTType.gif.identifier as CFString, 2, nil))
        for _ in 0..<2 { CGImageDestinationAddImage(writer, try picture(), nil) }
        try #require(CGImageDestinationFinalize(writer))
        let target = folder.appending(path: "target.gif")
        try LocationRemoval.cleanImage(source, to: target)
        let copy = try #require(CGImageSourceCreateWithURL(target as CFURL, nil))
        #expect(CGImageSourceGetCount(copy) == 2, "An animation keeps all its pictures")

        try (Data(contentsOf: source) + Data("<exif:GPSLatitude>36,24N</exif:GPSLatitude>".utf8)).write(to: source)
        try FileManager.default.removeItem(at: target)
        #expect(throws: LibraryError.locationNotRemovable) { try LocationRemoval.cleanImage(source, to: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: Videos

    private func item(_ identifier: AVMetadataIdentifier, _ value: String, _ type: CFString = kCMMetadataBaseDataType_UTF8) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.dataType = type as String
        item.value = value as NSString
        return item
    }

    /// A film with the place in its fields and, on request, a track that logs it over time.
    private func film(_ type: AVFileType, metadata: [AVMetadataItem], log: Bool = false) async throws -> URL {
        let url = folder.appending(path: type == .mov ? "source.mov" : "source.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        writer.metadata = metadata
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        var places: AVAssetWriterInputMetadataAdaptor?
        if log {
            let specification = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709,
            ] as [CFString: Any]
            var format: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [specification] as CFArray, formatDescriptionOut: &format)
            let track = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
            places = AVAssetWriterInputMetadataAdaptor(assetWriterInput: track)
            writer.add(track)
        }
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try #require(buffer)
        if let places {
            let place = item(.quickTimeMetadataLocationISO6709, "+36.4618+025.3753/", kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709)
            #expect(places.append(AVTimedMetadataGroup(items: [place], timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 4, timescale: 10)))))
            places.assetWriterInput.markAsFinished()
        }
        for index in 0..<5 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(frames.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }

    @Test(arguments: [true, false])
    func removesLocationFromMovie(log: Bool) async throws {
        let source = try await film(.mov, metadata: [
            item(.quickTimeMetadataLocationISO6709, "+36.4618+025.3753/", kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709),
            item(.quickTimeMetadataDescription, "Oia-Text"),
            item(.quickTimeMetadataCreationDate, "2026-06-14T11:42:00+0200"),
        ], log: log)
        #expect(try contains("+36.4618", source))
        #expect(await !LocationRemoval.isClean(video: source))

        let target = folder.appending(path: "target.mov")
        try await LocationRemoval.cleanVideo(source, to: target)
        #expect(try !contains("+36.4618", target))
        #expect(try !contains("Oia-Text", target))
        let clean = AVURLAsset(url: target)
        let (tracks, duration) = try await clean.load(.tracks, .duration)
        #expect(tracks.map(\.mediaType) == [.video])
        #expect(duration.seconds > 0.3)
        #expect(try await tracks[0].load(.preferredTransform).b == 1)
        let date = try await AVMetadataItem.metadataItems(from: clean.load(.metadata), filteredByIdentifier: .quickTimeMetadataCreationDate).first?.load(.stringValue)
        #expect(date == "2026-06-14T11:42:00+0200")
    }

    @Test func removesLocationFromMP4() async throws {
        let source = try await film(.mp4, metadata: [item(.quickTimeUserDataLocationISO6709, "+36.4618+025.3753/")])
        let target = folder.appending(path: "target.mp4")
        try await LocationRemoval.cleanVideo(source, to: target)
        #expect(try !contains("+36.4618", target))
        #expect(await LocationRemoval.isClean(video: target))
    }
}
