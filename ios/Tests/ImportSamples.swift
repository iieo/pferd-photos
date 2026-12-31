import AVFoundation
import Compression
import ImageIO
import UIKit
import UniformTypeIdentifiers
import zlib

/// Builds the files an import reads, so that no real export has to be part of the project.
enum ImportSamples {
    static func jpeg(_ seed: Int, exif: String? = nil, pair: String? = nil) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 240), format: format).image { context in
            UIColor(hue: CGFloat(seed % 17) / 17, saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
            "\(seed) \(UUID())".draw(at: CGPoint(x: 10, y: 100), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
        }
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil), let picture = image.cgImage else { return Data() }
        var fields: [CFString: Any] = [:]
        if let exif { fields[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: exif, kCGImagePropertyExifOffsetTimeOriginal: "+02:00"] }
        if let pair { fields[kCGImagePropertyMakerAppleDictionary] = ["17": pair] }
        CGImageDestinationAddImage(writer, picture, fields as CFDictionary)
        CGImageDestinationFinalize(writer)
        return data as Data
    }

    static func video(pair: String?) async throws -> Data {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // An old date, so that it does not lie above the photos the walkthrough expects at the top.
        for (identifier, value) in [(AVMetadataIdentifier.quickTimeMetadataContentIdentifier, pair), (.quickTimeMetadataCreationDate, "2019-05-02T10:00:00+0200")] {
            guard let value else { continue }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata.append(item)
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        let moment = pair == nil ? nil : stillMoment()
        if let moment { writer.add(moment.assetWriterInput) }
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        if let moment {
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier(rawValue: stillKey)
            item.value = 0 as NSNumber
            item.dataType = kCMMetadataBaseDataType_SInt8 as String
            moment.append(AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(start: CMTime(value: 15, timescale: 30), duration: CMTime(value: 1, timescale: 30))))
            moment.assetWriterInput.markAsFinished()
        }
        for frame in 0..<30 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(frame * 8), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return try Data(contentsOf: url)
    }

    private static let stillKey = "mdta/com.apple.quicktime.still-image-time"

    /// The track of a Live Photo that says when the photo was taken. Without it nothing can edit the pair.
    private static func stillMoment() -> AVAssetWriterInputMetadataAdaptor {
        var format: CMFormatDescription?
        let key = [kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: stillKey, kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt8 as String]
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [key] as CFArray, formatDescriptionOut: &format)
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format))
    }

    static func note(_ title: String, taken: Int? = nil, description: String = "", favorite: Bool = false, trashed: Bool = false, place: (Double, Double)? = nil, kind: String? = nil) -> Data {
        var fields: [String: Any] = ["title": title, "description": description]
        if let taken { fields["photoTakenTime"] = ["timestamp": String(taken), "formatted": "x"] }
        if favorite { fields["favorited"] = true }
        if trashed { fields["trashed"] = true }
        fields["geoData"] = ["latitude": place?.0 ?? 0, "longitude": place?.1 ?? 0, "altitude": 0]
        if let kind { fields["ente"] = ["type": kind] }
        return (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
    }

    // MARK: ZIP

    struct ZipPart {
        var path: String
        var data: Data
        var isPacked = true
        /// Lies for the tests.
        var size: UInt32?
        var largeSize: UInt64?
        /// 8 is deflate, 0 is stored.
        var method: UInt16?
        var crc: UInt32?
        var mode: UInt32 = 0o100644
        var flags: UInt16 = 0x800
        var sharesOffset = false
        var isLarge = false
    }

    static func zip(_ parts: [ZipPart], count: UInt16? = nil) -> Data {
        var body = Data(), directory = Data()
        var last: UInt32 = 0
        for part in parts {
            let packed = part.isPacked ? deflate(part.data) : part.data
            let crc = part.crc ?? UInt32(part.data.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) })
            let name = Data(part.path.utf8)
            let size = part.size ?? UInt32(part.data.count)
            if !part.sharesOffset { last = UInt32(body.count) }
            let shared = Data([part.flags, part.method ?? (part.isPacked ? 8 : 0), 0, 0]) + Data([crc])
            body += Data([0x0403_4B50 as UInt32]) + Data([20 as UInt16]) + shared + Data([UInt32(packed.count), size]) + Data([UInt16(name.count), 0]) + name + packed
            let extra = part.isLarge ? Data([1 as UInt16, 24]) + Data([part.largeSize ?? UInt64(size), UInt64(packed.count), UInt64(last)]) : Data()
            let numbers: [UInt32] = part.isLarge ? [.max, .max] : [UInt32(packed.count), size]
            directory += Data([0x0201_4B50 as UInt32]) + Data([0x0314 as UInt16, 20]) + shared + Data(numbers) + Data([UInt16(name.count), UInt16(extra.count), 0, 0, 0]) + Data([part.mode << 16, part.isLarge ? .max : last]) + name + extra
        }
        let number = count ?? UInt16(parts.count)
        return body + directory + Data([0x0605_4B50 as UInt32]) + Data([0 as UInt16, 0, number, number]) + Data([UInt32(directory.count), UInt32(body.count)]) + Data([0 as UInt16])
    }

    private static func deflate(_ data: Data) -> Data {
        var output = Data(count: data.count + 1000)
        let count = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count, source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        return output.prefix(count)
    }
}

private extension Data {
    init<T: FixedWidthInteger>(_ numbers: [T]) {
        self = numbers.reduce(into: Data()) { data, number in Swift.withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) } }
    }
}
