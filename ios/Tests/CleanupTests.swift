import CoreImage
import CoreImage.CIFilterBuiltins
@testable import PhotosApp
import Testing
import UIKit

@Suite struct CleanupTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    @Test func favoritesAreNeverSuggested() {
        for kind in Cleanup.Kind.allCases {
            var photo = Cleanup.Facts(isVideo: kind == .videos, isScreenshot: kind == .screenshots, date: .distantPast, bytes: 1 << 40, isBlurred: true)
            #expect(Cleanup.fits(photo, kind, now: now))
            photo.isFavorite = true
            #expect(!Cleanup.fits(photo, kind, now: now))
        }
    }

    @Test func onlyWhatIsCertain() {
        #expect(!Cleanup.fits(.init(isVideo: true, bytes: nil), .videos))
        #expect(!Cleanup.fits(.init(isVideo: true, bytes: 49_999_999), .videos))
        #expect(!Cleanup.fits(.init(isPortraitOrBurst: true, isBlurred: true), .blurred))
        #expect(!Cleanup.fits(.init(isScreenshot: true, date: nil), .screenshots, now: now))
        #expect(!Cleanup.fits(.init(isScreenshot: true, date: now.addingTimeInterval(-29 * 86400)), .screenshots, now: now))
        #expect(Cleanup.fits(.init(isScreenshot: true, date: now.addingTimeInterval(-31 * 86400)), .screenshots, now: now))
    }

    @Test func sumsSayWhenSomethingIsMissing() {
        let found = CleanupFinder.Found(bytes: ["a": 5, "b": 7])
        #expect(found.sum(["a", "b"]) == (12, true))
        #expect(found.sum(["a", "c"]) == (5, false))
    }

    @Test func whatIsShownKeepsItsPlace() {
        #expect(Cleanup.settled(["c", "a", "b"], after: []) == ["c", "a", "b"])
        #expect(Cleanup.settled(["new", "b", "a"], after: ["a", "b"]) == ["a", "b", "new"])
        #expect(Cleanup.settled(["b", "new"], after: ["a", "b"]) == ["b", "new"], "What is gone leaves")
        #expect(Cleanup.settled([], after: ["a"]).isEmpty)
    }

    // MARK: Sharpness

    /// Many edges in every part of the picture.
    private func pattern(blur: Double = 0, onlyAround: Bool = false) throws -> CGImage {
        let size = CGSize(width: 1024, height: 768)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for row in 0..<16 { for column in 0..<22 {
                UIColor(hue: CGFloat((row * 7 + column * 5) % 11) / 11, saturation: 0.7, brightness: (row + column).isMultiple(of: 2) ? 0.2 : 0.9, alpha: 1).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: column * 48, y: row * 48, width: 40, height: 36))
            } }
        }
        let sharp = try #require(CIImage(image: picture))
        guard blur > 0 else { return try #require(picture.cgImage) }
        var result = sharp.clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: sharp.extent)
        if onlyAround { result = sharp.cropped(to: CGRect(x: 350, y: 200, width: 320, height: 340)).composited(over: result) }
        return try #require(CIContext().createCGImage(result, from: sharp.extent))
    }

    @Test func blurIsMeasured() throws {
        let sharp = try #require(Sharpness.blur(of: pattern())), soft = try #require(Sharpness.blur(of: pattern(blur: 8)))
        #expect(sharp < Sharpness.blurred)
        #expect(soft > Sharpness.blurred)
        #expect(sharp < soft)
    }

    @Test func softBackgroundIsOnPurpose() throws {
        #expect(try #require(Sharpness.blur(of: pattern(blur: 8, onlyAround: true))) < Sharpness.blurred)
    }

    @Test func nothingToSeeIsNoVerdict() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 800)).image { UIColor.gray.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 800, height: 800)) }
        #expect(try Sharpness.blur(of: #require(image.cgImage)) == nil)
    }

    // MARK: Compare

    @Test func bothPhotosStayInTheFrame() {
        let size = CGSize(width: 400, height: 600)
        #expect(CompareView().moved(by: CGSize(width: 50, height: 50), in: size) == CompareView())
        let near = CompareView().zoomed(by: 2, at: CGPoint(x: 100, y: 0), in: size)
        #expect(near == CompareView(zoom: 2, offset: CGSize(width: -100, height: 0)))
        #expect(near.moved(by: CGSize(width: -900, height: 900), in: size).offset == CGSize(width: -200, height: 300))
        #expect(near.zoomed(by: 0.1, at: .zero, in: size) == CompareView())
        #expect(near.zoomed(by: 100, at: .zero, in: size).zoom == CompareView.maximum)
    }
}
