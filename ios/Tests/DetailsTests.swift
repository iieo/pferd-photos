import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PhotosApp

private let german = FactText(locale: Locale(identifier: "de_DE"))
private let english = FactText(locale: Locale(identifier: "en_US"))

struct FileFactsTests {
    @Test func readsWhatACameraWrites() {
        var facts = FileFacts()
        facts.read([
            kCGImagePropertyProfileName: "Display P3", kCGImagePropertyDepth: 8,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 15 Pro", kCGImagePropertyTIFFSoftware: "19.1", kCGImagePropertyTIFFArtist: "Mia"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "iPhone 15 Pro back triple camera 6.765mm f/1.78", kCGImagePropertyExifFNumber: 1.7799, kCGImagePropertyExifExposureTime: 1.0 / 120, kCGImagePropertyExifISOSpeedRatings: [64],
                kCGImagePropertyExifFocalLength: 6.765, kCGImagePropertyExifFocalLenIn35mmFilm: 24, kCGImagePropertyExifExposureBiasValue: 0.333, kCGImagePropertyExifFlash: 16, kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
            ],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSImgDirection: 184.2],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "Am See"],
        ])
        #expect(facts.model == "iPhone 15 Pro" && facts.software == "19.1" && facts.author == "Mia" && facts.caption == "Am See")
        #expect(facts.iso == 64 && facts.focal35 == 24 && facts.hasFlashed == false && facts.offsetMinutes == 120 && facts.direction == 184.2)
        #expect(facts.profile == "Display P3" && facts.depth == 8 && !facts.isHDR)
        #expect(german.shot(facts)?.shown == "24\u{00A0}mm   ƒ\u{2009}1,8   1/120\u{00A0}s   ISO\u{00A0}64")
        #expect(english.shot(facts)?.shown.contains("ƒ\u{2009}1.8") == true)
        #expect(FactText.lens(facts.lens, model: facts.model) == "back triple camera 6.765mm f/1.78")
    }

    @Test func distrustsEveryValue() {
        var facts = FileFacts()
        facts.read([
            kCGImagePropertyDepth: -8, kCGImagePropertyProfileName: 7,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "\u{0}\u{7}\n ", kCGImagePropertyTIFFMake: "A\u{202E}B\u{0}C", kCGImagePropertyTIFFSoftware: String(repeating: "x", count: 100_000), kCGImagePropertyTIFFImageDescription: "OLYMPUS DIGITAL CAMERA"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifFNumber: Double.nan, kCGImagePropertyExifExposureTime: 0, kCGImagePropertyExifISOSpeedRatings: [Double.infinity], kCGImagePropertyExifFocalLength: -3,
                kCGImagePropertyExifFocalLenIn35mmFilm: "24", kCGImagePropertyExifExposureBiasValue: 1e300, kCGImagePropertyExifFlash: 32, kCGImagePropertyExifOffsetTimeOriginal: "+99:00",
            ],
            kCGImagePropertyGPSDictionary: "nothing",
        ])
        #expect(facts.make == "A B C" && facts.model == nil && facts.profile == nil && facts.depth == nil && facts.caption == nil)
        #expect(facts.software?.count == 121)
        #expect(german.shot(facts) == nil && facts.bias == nil && facts.hasFlashed == nil && facts.offsetMinutes == nil)
        #expect(german.groups(facts, KeptFacts(), isVideo: false).count == 2)
        #expect(german.groups(FileFacts(), KeptFacts(), isVideo: false).isEmpty)
    }

    @Test func keepsEmojiAndEndsLongText() {
        #expect(Clean.text("  Familie 👨‍👩‍👧  am\tSee ") == "Familie 👨‍👩‍👧 am See")
        #expect(Clean.text("abcdef", limit: 3) == "abc…")
        #expect(Clean.text(String(repeating: "\u{0301}", count: 1_000_000))?.unicodeScalars.count ?? 0 <= 500)
    }

    @Test(arguments: [("+02:00", 120), ("-0330", -210), ("Z", 0), ("+14:00", 840)]) func readsTimeZones(_ text: String, _ minutes: Int) { #expect(Clean.offset(text) == minutes) }
    @Test(arguments: ["", "2", "+2:00", "+15:00", "+01:75", "UTC"]) func refusesTimeZones(_ text: String) { #expect(Clean.offset(text) == nil) }

    @Test func namesFormatsAndCodecs() {
        #expect(FileFacts.format(.heic) == "HEIC" && FileFacts.format(.jpeg) == "JPEG" && FileFacts.format(.png) == "PNG" && FileFacts.format(.tiff) == "TIFF")
        #expect(FileFacts.format(.quickTimeMovie) == "MOV" && FileFacts.format(.mpeg4Movie) == "MP4")
        #expect(UTType("com.adobe.raw-image").flatMap(FileFacts.format)?.hasPrefix("RAW") == true)
        #expect(FileFacts.codec(kCMVideoCodecType_HEVC) == "HEVC" && FileFacts.codec(kCMVideoCodecType_H264) == "H.264" && FileFacts.codec(kAudioFormatMPEG4AAC) == "AAC")
        #expect(FileFacts.codec(0) == "?" && FileFacts.codec(0x7878_7878) == "xxxx")
    }

    @Test func readsAFile() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let context = try #require(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), [kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8], kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Kamera 1"]] as CFDictionary)
        #expect(CGImageDestinationFinalize(writer))
        var facts = FileFacts()
        facts.read(pictureAt: url)
        #expect(facts.format == "JPEG" && facts.aperture == 2.8 && facts.model == "Kamera 1" && facts.bytes ?? 0 > 0 && !facts.isHDR)
        // Neither a missing file nor one that is no picture may do harm.
        var nothing = FileFacts()
        nothing.read(pictureAt: url.appending(path: "none"))
        try Data("no picture".utf8).write(to: url)
        nothing.read(pictureAt: url)
        #expect(nothing.format == nil && nothing.model == nil)
    }
}

struct FactTextTests {
    @Test func writesExposures() {
        #expect(german.exposure(1.0 / 8000) == "1/8000\u{00A0}s" && german.exposure(0.25) == "1/4\u{00A0}s" && german.exposure(0.5) == "0,5\u{00A0}s" && german.exposure(30) == "30\u{00A0}s")
        #expect(german.bias(-0.67) == "-0,7\u{00A0}EV" && german.bias(0) == "0\u{00A0}EV")
    }

    @Test func namesCameras() {
        #expect(FactText.camera(make: "Apple", model: "iPhone 15 Pro") == "iPhone 15 Pro")
        #expect(FactText.camera(make: "NIKON CORPORATION", model: "NIKON Z 6") == "NIKON Z 6")
        #expect(FactText.camera(make: "SONY", model: "ILCE-7M3") == "Sony ILCE-7M3")
        #expect(FactText.camera(make: "samsung", model: "SM-S921B") == "samsung SM-S921B")
        #expect(FactText.camera(make: "Leica", model: nil) == "Leica" && FactText.camera(make: nil, model: nil) == nil)
    }

    @Test func measures() {
        #expect(german.megapixels(4032, 3024) == "12\u{00A0}MP" && german.megapixels(1920, 1080) == "2,1\u{00A0}MP" && german.megapixels(100, 100) == nil && german.megapixels(-1, .max) == nil)
        #expect(german.ratio(4032, 3024) == "4:3" && german.ratio(3024, 4032) == "3:4" && german.ratio(1080, 1920) == "9:16" && german.ratio(1179, 2556) == "9:19,5" && german.ratio(500, 500) == "1:1")
        #expect(german.ratio(9000, 3800) == "2,37:1" && german.ratio(0, 5) == nil && german.ratio(1_000_000, 1) == nil)
        #expect(german.bitRate(12_400_000) == "12,4 Mbit/s" && german.bitRate(640_000) == "640 kbit/s")
        #expect(FactText.zone(120) == "UTC+2" && FactText.zone(-210) == "UTC−3:30" && FactText.zone(345) == "UTC+5:45" && FactText.zone(0) == "UTC")
        #expect(german.height(519.6) == "520\u{00A0}m" && german.height(.nan) == nil)
        #expect(FactText.direction(0) == FactText.direction(359) && FactText.direction(180) != FactText.direction(90))
    }

    @Test func saysWhereAPhotoIs() {
        let here = KeptFacts(isInCloud: false, isOnDevice: true, server: "fotos.example.org", saved: .now)
        #expect(german.groups(FileFacts(), here, isVideo: false).first?.facts.count == 3)
        let away = KeptFacts(isInCloud: true, isOnDevice: true)
        #expect(german.groups(FileFacts(), away, isVideo: false).first?.facts.map(\.label).contains("iCloud") == true)
    }

    @Test func labelsAreUnique() {
        let file = FileFacts(name: "a", format: "HEIC", bytes: 1, width: 4, height: 3, make: "a", model: "b", lens: "c", aperture: 2, exposure: 1, iso: 100, focal: 5, focal35: 24, bias: 1, hasFlashed: true, direction: 1, profile: "p", depth: 8, isHDR: true, seconds: 3, frameRate: 30, codec: "HEVC", bitRate: 1, sound: "AAC", software: "s", author: "a", copyright: "c", caption: "t", offsetMinutes: 0)
        let kept = KeptFacts(kinds: ["Live Photo"], isInCloud: true, isOnDevice: true, server: "s", saved: .now, origin: "o", sharedBy: "p", changed: .now)
        for group in german.groups(file, kept, isVideo: true) { #expect(Set(group.facts.map(\.label)).count == group.facts.count) }
    }
}

struct PlaceFactsTests {
    @Test func namesTheTown() async throws {
        let munich = try #require(PlaceFacts(latitude: 48.137, longitude: 11.575, meters: 520))
        #expect(await munich.named(isGerman: true, home: "DE").name == "München, Bayern")
        #expect(await munich.named(isGerman: false, home: "US").name == "Munich, Germany")
        let ocean = try #require(PlaceFacts(latitude: -40, longitude: -140, meters: nil))
        #expect(await ocean.named(isGerman: true).name == nil)
        #expect(PlaceFacts(latitude: .nan, longitude: 0, meters: nil) == nil && PlaceFacts(latitude: 91, longitude: 0, meters: nil) == nil)
    }
}

struct SubjectTests {
    private let map: SubjectMap = {
        var labels = [UInt8](repeating: 0, count: 100 * 80)
        for row in 20..<40 { for column in 10..<30 { labels[row * 100 + column] = 1 } }
        for row in 50..<60 { for column in 70..<90 { labels[row * 100 + column] = 2 } }
        return SubjectMap(width: 100, height: 80, labels: labels)!
    }()

    @Test func findsWhatIsUnderTheFinger() {
        #expect(map.subject(at: CGPoint(x: 0.2, y: 0.4)) == 1 && map.subject(at: CGPoint(x: 0.8, y: 0.7)) == 2)
        #expect(map.subject(at: CGPoint(x: 0.31, y: 0.4)) == 1, "Just beside it")
        #expect(map.subject(at: CGPoint(x: 0.5, y: 0.5)) == nil && map.subject(at: CGPoint(x: 1, y: 1)) == nil && map.subject(at: CGPoint(x: -1, y: 0)) == nil && map.subject(at: CGPoint(x: CGFloat.nan, y: 0)) == nil)
        #expect(SubjectMap(width: 2, height: 2, labels: [0]) == nil)
    }

    @Test func surroundsIt() throws {
        let area = try #require(map.area(of: [1]))
        #expect(area.contains(CGRect(x: 0.1, y: 0.25, width: 0.2, height: 0.25)) && area.width < 0.3 && area.height < 0.4)
        #expect(try #require(map.area(of: [1, 2])).contains(CGPoint(x: 0.89, y: 0.74)) && map.area(of: [3]) == nil)
    }

    @Test func pictureCarriesNothingElse() async throws {
        let context = try #require(CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        let picture = try #require(context.makeImage())
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, picture, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 36.4, kCGImagePropertyGPSLatitudeRef: "N"], kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Kamera 1"], kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGAuthor: "Mia"],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(writer))
        for plain in [try #require(PlainPNG.plain(data as Data)), try #require(await PlainPNG.data(picture))] {
            for word in ["eXIf", "tEXt", "iTXt", "zTXt", "tIME", "Kamera 1", "Mia"] { #expect(plain.range(of: Data(word.utf8)) == nil) }
            let source = try #require(CGImageSourceCreateWithData(plain as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            #expect(properties?[kCGImagePropertyGPSDictionary] == nil && properties?[kCGImagePropertyHasAlpha] as? Bool == true)
            #expect(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width == 20)
        }
        #expect(PlainPNG.plain(Data("no picture".utf8)) == nil && PlainPNG.plain((data as Data).dropLast(20)) == nil)
    }
}
