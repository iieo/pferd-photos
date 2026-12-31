import PhotoClient
import SwiftUI

/// Where a face is.
nonisolated struct FaceCover: Hashable, Sendable, Identifiable {
    let file: String
    let face: String
    let area: CGRect

    var id: String { file + "/" + face }
    var ref: FaceRef { FaceRef(fileId: file, faceId: face) }

    init(_ face: Face) {
        file = face.fileId
        self.face = face.id
        area = CGRect(x: face.area.x, y: face.area.y, width: face.area.width, height: face.area.height)
    }
}

/// Cuts faces out of photos. The cuts stay in memory only.
nonisolated enum FacePicture {
    private nonisolated(unsafe) static let cuts: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 40 << 20
        return cache
    }()

    static func forget() { cuts.removeAllObjects() }

    /// `photo` is the photo of this device it was saved from. `evenLocked` only where the photo itself is open.
    static func load(_ cover: FaceCover, photo: PhotoItem?, pixels: Int, evenLocked: Bool = false) async -> UIImage? {
        let isLocked = await FacePeople.shared.isLocked(cover.file)
        guard evenLocked || !isLocked else { return nil }
        let pixels = pixels <= 180 ? 180 : 480
        let key = "\(cover.id) \(pixels)" as NSString
        if let known = cuts.object(forKey: key) { return known }
        let share = max(0.02, max(cover.area.width, cover.area.height) * room)
        let wanted = min(2400, max(512, CGFloat(pixels) / share))
        guard let whole = await picture(cover.file, photo: photo, pixels: wanted, evenLocked: evenLocked), !Task.isCancelled, let cut = await cut(whole, cover.area, pixels: pixels) else { return nil }
        // Together with the question, so that nothing gets in after the pictures were forgotten.
        return await MainActor.run {
            guard !FacePeople.shared.isLocked(cover.file) else { return evenLocked ? cut : nil }
            cuts.setObject(cut, forKey: key, cost: pixels * pixels * 4)
            return cut
        }
    }

    static func picture(_ file: String, photo: PhotoItem?, pixels: CGFloat, evenLocked: Bool = false) async -> UIImage? {
        func isOpen() async -> Bool { if evenLocked { true } else { await !FacePeople.shared.isLocked(file) } }
        guard await isOpen() else { return nil }
        var image: UIImage?
        if let asset = photo?.asset { image = await ImageLoader.image(for: asset, pixels: CGSize(width: pixels, height: pixels), fill: false) }
        if image == nil { image = await BackupMedia.image(ofFile: file, pixels: pixels) }
        // Loading takes a while, it may have been locked since.
        return await isOpen() ? image : nil
    }

    /// Hair and chin belong to a face, but not to what is found as one.
    private static let room: CGFloat = 1.6

    /// A square around the face that stays inside the picture.
    static func square(around area: CGRect, in size: CGSize) -> CGRect {
        let face = CGRect(x: area.minX * size.width, y: area.minY * size.height, width: area.width * size.width, height: area.height * size.height)
        let side = min(max(face.width, face.height) * room, size.width, size.height)
        return CGRect(x: min(max(0, face.midX - side / 2), size.width - side), y: min(max(0, face.midY - side / 2), size.height - side), width: side, height: side)
    }

    @concurrent
    private static func cut(_ image: UIImage, _ area: CGRect, pixels: Int) async -> UIImage? {
        let square = square(around: area, in: image.size)
        guard square.width > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let side = CGFloat(pixels), scale = side / square.width
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: -square.minX * scale, y: -square.minY * scale, width: image.size.width * scale, height: image.size.height * scale))
        }
    }
}

extension EnvironmentValues {
    /// For what belongs to a photo that is open itself, also out of a locked album.
    @Entry var showsLockedFaces = false
}

/// The face of a person. The name next to it says who it is, so VoiceOver skips it.
struct FaceImage: View {
    let cover: FaceCover?
    let side: CGFloat
    var isRound = true

    init(_ person: FacePerson, side: CGFloat, isRound: Bool = true) { self.init(cover: person.cover, side: side, isRound: isRound) }

    init(cover: FaceCover?, side: CGFloat, isRound: Bool = true) { (self.cover, self.side, self.isRound) = (cover, side, isRound) }

    var body: some View { FaceSquare(cover: cover, pixels: side * 3).frame(width: side, height: side).clipShape(isRound ? AnyShape(.circle) : AnyShape(.rect(cornerRadius: min(14, side / 5)))) }
}

/// Fills the square it is given.
struct FaceSquare: View {
    let cover: FaceCover?
    var pixels: CGFloat = 360
    @State private var image: UIImage?
    @Environment(\.showsLockedFaces) private var showsLocked

    var body: some View {
        Theme.pale
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill().accessibilityIgnoresInvertColors() } else { Image(systemName: "person.fill").font(.system(size: 20)).foregroundStyle(Theme.muted) }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: cover) {
                image = nil
                guard let cover else { return }
                let loaded = await FacePicture.load(cover, photo: FacePeople.shared.photo(ofFile: cover.file), pixels: Int(pixels), evenLocked: showsLocked)
                if !Task.isCancelled { image = loaded }
            }
    }
}

/// The whole photo with a line around the face, shown while it is held.
struct FacePhotoPreview: View {
    let cover: FaceCover
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 8) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().overlay {
                        GeometryReader { space in
                            RoundedRectangle(cornerRadius: 6).strokeBorder(.black.opacity(0.6), lineWidth: 5)
                                .overlay { RoundedRectangle(cornerRadius: 6).inset(by: 1).strokeBorder(.white, lineWidth: 3) }
                                .frame(width: cover.area.width * space.size.width, height: cover.area.height * space.size.height)
                                .offset(x: cover.area.minX * space.size.width, y: cover.area.minY * space.size.height)
                        }
                    }
                } else { ProgressView().frame(width: 280, height: 280) }
            }
            if let date = FacePeople.shared.photo(ofFile: cover.file)?.date {
                Text(date, format: .dateTime.day().month(.wide).year()).font(.brand(15, .medium)).padding(.bottom, 10)
            }
        }
        .background(Theme.background)
        .foregroundStyle(Theme.ink)
        .task { image = await FacePicture.picture(cover.file, photo: FacePeople.shared.photo(ofFile: cover.file), pixels: 1000) }
    }
}

extension View {
    /// Hold it to see the photo, for VoiceOver it is an action.
    func showsPhoto(of cover: FaceCover, open: @escaping (FaceCover) -> Void) -> some View {
        contextMenu { Button("Foto zeigen", systemImage: "photo") { open(cover) } } preview: { FacePhotoPreview(cover: cover) }
            .accessibilityAction(named: "Foto zeigen") { open(cover) }
    }
}
