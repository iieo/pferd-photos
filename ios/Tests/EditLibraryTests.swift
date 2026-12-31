import AVFoundation
import CoreImage
import Foundation
import Photos
import Testing
import UniformTypeIdentifiers
@testable import PhotosApp

/// Edits photos in the real library of the simulator and leaves none of its own behind it did not make itself.
@Suite(.serialized) @MainActor struct EditLibraryTests {
    private func create(_ parts: [(PHAssetResourceType, Data)]) async throws -> PHAsset {
        nonisolated(unsafe) var id = ""
        // The library takes films only from a file.
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [(PHAssetResourceType, URL)] = []
        for (type, data) in parts {
            let url = folder.appending(path: type == .photo ? "photo.jpg" : "film.mov")
            try data.write(to: url)
            files.append((type, url))
        }
        let resources = files
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            for (type, url) in resources { request.addResource(with: type, fileURL: url, options: nil) }
            // Old, so that it does not lie above the photos the walkthrough expects at the top.
            request.creationDate = Date(timeIntervalSince1970: 1_200_000_000)
            request.location = CLLocation(latitude: 48.1, longitude: 11.5)
            id = request.placeholderForCreatedAsset?.localIdentifier ?? ""
        }
        return try fresh(id)
    }

    private func fresh(_ id: String) throws -> PHAsset { try #require(PhotoSource.items(ids: [id]).fetch().firstObject) }

    private func data(_ asset: PHAsset, _ type: PHAssetResourceType) async throws -> Data? {
        guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == type }) else { return nil }
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil)
        return try Data(contentsOf: url)
    }

    private func save(_ asset: PHAsset, _ edit: (inout EditRecipe) -> Void) async throws -> PHAsset {
        let source = try await EditSource.open(.device(asset))
        defer { source.close() }
        var recipe = source.recipe
        edit(&recipe)
        let output = try await EditSave.render(recipe, source)
        #expect(try await EditSave.commit([(asset, output)]))
        return try fresh(asset.localIdentifier)
    }

    @Test func originalComesBackByteForByte() async throws {
        let sample = ImportSamples.jpeg(3)
        var asset = try await create([(.photo, sample)])
        // What the library made of it before anything was edited.
        let original = try #require(try await data(asset, .photo))
        #expect(await EditSource.canEdit(.device(asset)))
        asset = try await save(asset) { recipe in
            recipe.frame.choose(.square, isPortrait: false, of: CGSize(width: 320, height: 240))
            recipe.look[.exposure] = 0.3
        }
        #expect(asset.hasAdjustments)
        #expect((asset.pixelWidth, asset.pixelHeight) == (240, 240))
        #expect(asset.location != nil)
        #expect(try await data(asset, .photo) == original)
        #expect(AssetExport.resources(of: asset).map(\.part) == [nil, .original])
        let first = await AssetExport.signature(of: asset)

        // The sliders are where they were, and the start is the original again.
        let source = try await EditSource.open(.device(asset))
        #expect(source.recipe.look[.exposure] == 0.3 && source.recipe.frame.aspect == .square && !source.isForeign)
        #expect(try Data(contentsOf: source.url) == original)
        source.close()
        asset = try await save(asset) { $0.look[.exposure] = 0.1 }
        #expect(await AssetExport.signature(of: asset) != first)
        #expect(asset.pixelWidth == 240)

        // Sharing takes the edited version, never the original.
        let shared = try await ShareExport.files(for: [.device(asset)])
        defer { ShareExport.removeOldFiles() }
        #expect(CIImage(contentsOf: try #require(shared.urls.first))?.extent.size == CGSize(width: 240, height: 240))

        _ = try await EditSave.revert(asset)
        asset = try fresh(asset.localIdentifier)
        #expect(!asset.hasAdjustments && asset.pixelWidth == 320)
        #expect(try await data(asset, .photo) == original)
        #expect(AssetExport.resources(of: asset).map(\.part) == [nil])
    }

    @Test func editsOfOtherAppsAreTheStart() async throws {
        let sample = ImportSamples.jpeg(4)
        var asset = try await create([(.photo, sample)])
        // What the library made of it before anything was edited.
        let original = try #require(try await data(asset, .photo))
        let source = try await EditSource.open(.device(asset))
        let output = PHContentEditingOutput(contentEditingInput: try #require(source.input))
        output.adjustmentData = PHAdjustmentData(formatIdentifier: "org.example.other", formatVersion: "7", data: Data("x".utf8))
        var recipe = EditRecipe()
        recipe.frame.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        try await EditPicture(source.url).write(recipe, to: output.renderedContentURL, as: .jpeg)
        #expect(try await EditSave.commit([(asset, output)]))
        asset = try fresh(asset.localIdentifier)

        let other = try await EditSource.open(.device(asset))
        #expect(other.isForeign && other.recipe.isEmpty)
        #expect(CIImage(contentsOf: other.url)?.extent.width == 160)
        asset = try await save(asset) { $0.frame.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5) }
        #expect((asset.pixelWidth, asset.pixelHeight) == (160, 120))
        #expect(try await data(asset, .photo) == original)
        #expect(AssetExport.names(of: asset)?.count == 2)
    }

    @Test func livePhotoKeepsItsFilmOrLosesItWhenCovered() async throws {
        let pair = UUID().uuidString
        let (photo, film) = (ImportSamples.jpeg(5, pair: pair), try await ImportSamples.video(pair: pair))
        let first = try await create([(.photo, photo), (.pairedVideo, film)])
        try #require(first.mediaSubtypes.contains(.photoLive))

        let moving = try await save(first) { $0.frame.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1) }
        #expect(moving.mediaSubtypes.contains(.photoLive) && moving.pixelWidth == 160)
        #expect(AssetExport.names(of: moving)?.count == 4)

        let covered = try await save(moving) { $0.covers = [EditCover(corners: CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2).corners)] }
        let types = PHAssetResource.assetResources(for: covered).map(\.type)
        #expect(!types.contains(.fullSizePairedVideo), "\(types.map(\.rawValue)), live \(covered.mediaSubtypes.contains(.photoLive))")
        #expect(AssetExport.resources(of: covered).first { $0.part == .video } == nil)
        #expect(AssetExport.names(of: covered) != nil)
        _ = try await EditSave.revert(covered)
        let back = try fresh(first.localIdentifier)
        #expect(back.mediaSubtypes.contains(.photoLive))
        #expect(try await data(back, .photo) == photo)
        #expect(try await data(back, .pairedVideo) == film)
    }

    @Test func filmIsShortenedTurnedAndCut() async throws {
        let film = try await ImportSamples.video(pair: nil)
        var asset = try await create([(.video, film)])
        asset = try await save(asset) { $0.film.start = 0.4 }
        #expect(abs(asset.duration - 0.6) < 0.1)
        #expect((asset.pixelWidth, asset.pixelHeight) == (320, 240))
        #expect(try await data(asset, .video) == film)
        asset = try await save(asset) { $0.frame.turn() }
        #expect((asset.pixelWidth, asset.pixelHeight) == (240, 320))
        asset = try await save(asset) { recipe in
            recipe.frame.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5)
            recipe.look[.exposure] = 0.2
        }
        #expect((asset.pixelWidth, asset.pixelHeight) == (240, 160))
        #expect(AssetExport.resources(of: asset).map(\.part) == [nil, .original])
        _ = try await EditSave.revert(asset)
        #expect(try await data(try fresh(asset.localIdentifier), .video) == film)
    }

    /// A bright film in upright format, as phones make them.
    @Test func brightFilmStaysBright() async throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mov"), target = URL.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { for url in [url, target] { try? FileManager.default.removeItem(at: url) } }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 640, AVVideoHeightKey: 480,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020],
            AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: "HEVC_Main10_AutoLevel"],
        ])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 480, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 480])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            for (plane, value) in [(0, UInt16(900 << 6)), (1, UInt16(512 << 6))] {
                let count = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane) / 2
                CVPixelBufferGetBaseAddressOfPlane(buffer, plane)?.assumingMemoryBound(to: UInt16.self).update(repeating: value, count: count)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()

        var recipe = EditRecipe()
        recipe.frame.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5)
        try await EditVideo.write(recipe, from: url, to: target) { _ in }
        let made = AVURLAsset(url: target)
        let track = try #require(try await made.loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let facts = CMFormatDescriptionGetExtensions(format) as? [CFString: Any]
        #expect(facts?[kCMFormatDescriptionExtension_TransferFunction] as? String == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        #expect(try await EditVideo.upright(track) == CGSize(width: 480, height: 320))

        // Still above white, not pressed down to it.
        let reader = try AVAssetReader(asset: made)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
        reader.add(output)
        #expect(reader.startReading())
        let buffer = try #require(output.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let light = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt16.self)[row * 100 + 100] >> 6
        #expect(abs(Int(light) - 900) < 12, "\(light)")
    }
}
