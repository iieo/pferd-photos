// Makes the kinds of media that need Apple's own frameworks. Called by seed-ios.py:
//   swift scripts/seed-ios-media.swift <picture.jpg> <folder for the results> <latitude> <longitude> <date>...
// One date for every name in `Kind`, as 2026-06-12T10:00:00+0200.
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

enum Kind: String, CaseIterable { case video, slow, recording, live, burst, portrait, hdr }

struct Problem: Error, CustomStringConvertible { let description: String }

let arguments = CommandLine.arguments
guard arguments.count == 5 + Kind.allCases.count, let latitude = Double(arguments[3]), let longitude = Double(arguments[4]),
      let source = CGImageSourceCreateWithURL(URL(filePath: arguments[1]) as CFURL, nil), let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Problem(description: "Wrong arguments or no picture") }
let folder = URL(filePath: arguments[2])
let dates = Dictionary(uniqueKeysWithValues: zip(Kind.allCases, arguments[5...]))

func file(_ name: String) -> URL { folder.appending(path: name) }

// MARK: Pictures

/// `apple` are Apple's own entries in the EXIF data: 17 joins a Live Photo, 11 a burst.
func photo(_ name: String, _ kind: Kind, shift: Int = 0, apple: [String: Any] = [:], exif: [CFString: Any] = [:], depth: Bool = false) throws {
    let date = dates[kind]!, zone = date.suffix(5)
    var exif = exif
    exif[kCGImagePropertyExifDateTimeOriginal] = date.prefix(19).replacing("-", with: ":").replacing("T", with: " ")
    exif[kCGImagePropertyExifOffsetTimeOriginal] = "\(zone.prefix(3)):\(zone.suffix(2))"
    exif[kCGImagePropertyExifSubsecTimeOriginal] = String(format: "%03d", shift)
    exif[kCGImagePropertyExifFNumber] = 1.78
    exif[kCGImagePropertyExifISOSpeedRatings] = [64]
    exif[kCGImagePropertyExifExposureTime] = 1.0 / 500
    exif[kCGImagePropertyExifLensModel] = "iPhone 15 Pro back triple camera 6.765mm f/1.78"
    let properties: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 0.85,
        kCGImagePropertyExifDictionary: exif,
        kCGImagePropertyMakerAppleDictionary: apple,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 15 Pro"],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: abs(latitude), kCGImagePropertyGPSLatitudeRef: latitude < 0 ? "S" : "N",
            kCGImagePropertyGPSLongitude: abs(longitude), kCGImagePropertyGPSLongitudeRef: longitude < 0 ? "W" : "E",
        ],
    ]
    guard let image = picture.cropping(to: CGRect(x: shift, y: 0, width: picture.width - 100, height: picture.height)),
          let target = CGImageDestinationCreateWithURL(file(name) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Problem(description: name) }
    CGImageDestinationAddImage(target, image, properties as CFDictionary)
    if depth { try addDepth(to: target) }
    guard CGImageDestinationFinalize(target) else { throw Problem(description: name) }
}

/// Near in the middle, far at the edge.
func addDepth(to target: CGImageDestination) throws {
    let (width, height) = (320, 240)
    var values = [Float16](repeating: 0, count: width * height)
    for index in values.indices {
        let away = hypot(Double(index % width - width / 2), Double(index / width - height / 2))
        values[index] = away < 80 ? 2 : 0.3
    }
    let info: [CFString: Any] = [
        kCGImageAuxiliaryDataInfoData: values.withUnsafeBytes { Data($0) },
        kCGImageAuxiliaryDataInfoDataDescription: [
            kCGImagePropertyPixelFormat: kCVPixelFormatType_DisparityFloat16, kCGImagePropertyWidth: width, kCGImagePropertyHeight: height, kCGImagePropertyBytesPerRow: width * 2,
        ],
    ]
    let depth = try AVDepthData(fromDictionaryRepresentation: info)
    var type: NSString?
    guard let data = depth.dictionaryRepresentation(forAuxiliaryDataType: &type), let type else { throw Problem(description: "depth") }
    CGImageDestinationAddAuxiliaryDataInfo(target, type, data as CFDictionary)
}

// MARK: Videos

/// Moves slowly over the picture.
func video(_ name: String, _ kind: Kind, width: Int = 1920, height: Int = 1080, seconds: Int, rate: Int, entries: [String: String] = [:]) async throws {
    let writer = try AVAssetWriter(outputURL: file(name), fileType: .mov)
    var entries = entries
    entries["com.apple.quicktime.creationdate"] = dates[kind]!
    if kind != .recording { entries["com.apple.quicktime.location.ISO6709"] = String(format: "%+08.4f%+09.4f/", latitude, longitude) }
    entries["com.apple.quicktime.make"] = "Apple"
    entries["com.apple.quicktime.model"] = "iPhone 15 Pro"
    writer.metadata = entries.map { key, value in
        let item = AVMutableMetadataItem()
        (item.keySpace, item.key, item.value, item.dataType) = (.quickTimeMetadata, key as NSString, value as NSString, kCMMetadataBaseDataType_UTF8 as String)
        return item
    }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? Problem(description: name) }
    writer.startSession(atSourceTime: .zero)
    let scale = max(Double(width) / Double(picture.width), Double(height) / Double(picture.height)) * 1.15
    let size = CGSize(width: Double(picture.width) * scale, height: Double(picture.height) * scale)
    for frame in 0..<(seconds * rate) {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { throw Problem(description: name) }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let part = Double(frame) / Double(seconds * rate)
        context.draw(picture, in: CGRect(origin: CGPoint(x: (Double(width) - size.width) * part, y: (Double(height) - size.height) * part), size: size))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? Problem(description: name) }
            try await Task.sleep(for: .milliseconds(3))
        }
        adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(rate)))
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? Problem(description: name) }
}

// MARK: All of them

let pair = UUID().uuidString, burst = UUID().uuidString
try await video("video.mov", .video, seconds: 8, rate: 30)
try await video("slow.mov", .slow, width: 1280, height: 720, seconds: 3, rate: 240)
try await video("recording.mov", .recording, width: 886, height: 1920, seconds: 4, rate: 60, entries: ["com.apple.quicktime.author": "ReplayKitRecording"])
try photo("live.jpg", .live, apple: ["17": pair])
try await video("live.mov", .live, width: 1440, height: 1080, seconds: 2, rate: 30, entries: ["com.apple.quicktime.content.identifier": pair])
for index in 0..<6 { try photo("burst-\(index).jpg", .burst, shift: index * 16, apple: ["11": burst]) }
try photo("portrait.jpg", .portrait, exif: [kCGImagePropertyExifCustomRendered: 8], depth: true)
try photo("hdr.jpg", .hdr, exif: [kCGImagePropertyExifCustomRendered: 3])
