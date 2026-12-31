import CoreLocation
import ImageIO
import Photos
import SwiftUI

/// The sheet for landscape and very large text, elsewhere the list is pulled up below the photo.
struct DetailsView: View {
    let item: PhotoItem
    let actions: PhotoActions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Informationen", close: { dismiss() }).padding(.top, 10)
            ScrollView { DetailsList(item: item, actions: actions).padding(.bottom, 16) }.scrollBounceBehavior(.basedOnSize)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .presentationBackground(Theme.sheet)
        .foregroundStyle(Theme.ink)
        .tint(Theme.ink)
    }
}

struct DetailsList: View {
    let item: PhotoItem
    let actions: PhotoActions
    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine
    @Environment(\.openURL) private var openURL
    @State private var loaded: Facts?
    /// The photo whose faces are known.
    @State private var facesOf: String?
    /// The photo that has waited long enough for the server.
    @State private var lateFor: String?
    @State private var height = Self.lastHeight
    private static var lastHeight: CGFloat = 180

    private struct Facts {
        let id: String
        var file: FileFacts?
        var albums: [String] = []
        var place: CLLocationCoordinate2D?
    }

    /// Never what belongs to the photo before.
    private var facts: Facts? { loaded?.id == item.id ? loaded : nil }
    /// Everything appears at once, until then the list stays as tall as it was.
    private var isShown: Bool { facts != nil && facesOf == item.id || lateFor == item.id }

    var body: some View {
        VStack(spacing: 0) {
            fact(item.isVideo ? "video" : "photo", name, Text(measures))
                .accessibilityIdentifier("info-file")
            backup
            if isShown, let camera = facts?.file?.camera {
                Line()
                fact("camera", camera, Text("Kamera"))
            }
            FacePhotoRow(item: item) { [id = item.id] in facesOf = id }
                .frame(maxHeight: isShown ? nil : 0, alignment: .top)
                .clipped()
                .allowsHitTesting(isShown)
                .accessibilityHidden(!isShown)
            if isShown, let albums = facts?.albums, !albums.isEmpty {
                Line()
                fact("rectangle.stack", albums.formatted(), Text("Alben"))
            }
            if isShown, let location = facts?.place {
                Line()
                Button { openMap(location) } label: {
                    fact("mappin.and.ellipse", String(localized: "In Apple Karten öffnen"), Text(coordinates(location)), leadsOut: true)
                }
                .buttonStyle(.plain)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { new in
            guard isShown else { return }
            (height, Self.lastHeight) = (new, new)
        }
        .frame(minHeight: isShown ? nil : height, alignment: .top)
        .onChange(of: item.id) { (facesOf, lateFor) = (nil, nil) }
        .task(id: item) { await load() }
        .task(id: item.id) {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { lateFor = item.id }
        }
    }

    private func load() async {
        var new = Facts(id: item.id)
        switch item {
        case .device(let asset):
            new.albums = Self.albumTitles(asset)
            new.place = asset.location?.coordinate
            new.file = await FileFacts.load(asset)
        case .backup(let photo):
            if let details = try? await account.openSession()?.file(id: photo.fileID) {
                new.albums = account.snapshot?.albums.filter { details.albumIds.contains($0.id) }.map(\.title) ?? []
                new.place = details.location.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                new.file = FileFacts(name: details.name, bytes: details.originalBytes.map { Int(clamping: $0) }, camera: details.camera?.model)
            }
        }
        if !Task.isCancelled { loaded = new }
    }

    private var name: String {
        if let name = facts?.file?.name { return name }
        guard isShown else { return " " }
        return item.isVideo ? String(localized: "Video") : String(localized: "Foto")
    }

    @ViewBuilder
    private var backup: some View {
        if account.isSignedIn {
            Line()
            switch item {
            case .backup(let photo) where !photo.isOwn: fact("person.2", String(localized: "Aus einem geteilten Album"), Text("Gehört einer anderen Person"))
            case .backup: fact("checkmark.circle", String(localized: "In der Sicherung"), Text("Nicht auf diesem Gerät"))
            case .device(let asset):
                if engine.leftOut.contains(asset.localIdentifier) {
                    Button { actions.saveAgain(asset) } label: {
                        fact("arrow.up.circle", String(localized: "Wieder sichern"), Text("Die Kopie in der Sicherung wurde gelöscht"))
                    }
                    .buttonStyle(.plain)
                } else if account.fileID(item) != nil, !engine.unsaved.contains(asset.localIdentifier) {
                    fact("checkmark.circle", String(localized: "Gesichert"), Text("Auf diesem Gerät und in der Sicherung"))
                } else {
                    fact("arrow.up.circle", String(localized: "Noch nicht gesichert"), Text("Nur auf diesem Gerät"))
                }
            }
        }
    }

    private var measures: String {
        var parts = ["\(item.pixels.width) × \(item.pixels.height)"]
        if item.isVideo { parts.append(DateText.duration(item.duration)) }
        if let bytes = facts?.file?.bytes { parts.append(bytes.formatted(.byteCount(style: .file))) }
        return parts.joined(separator: "   ")
    }

    private func fact(_ icon: String, _ value: String, _ note: Text, leadsOut: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.brand(16, .medium)).multilineTextAlignment(.leading)
                note.font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
            if leadsOut {
                Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(minHeight: 56)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func coordinates(_ location: CLLocationCoordinate2D) -> String {
        let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(4))
        return "\(location.latitude.formatted(style)), \(location.longitude.formatted(style))"
    }

    private func openMap(_ location: CLLocationCoordinate2D) {
        var link = URLComponents(string: "https://maps.apple.com/")
        link?.queryItems = [URLQueryItem(name: "ll", value: "\(location.latitude),\(location.longitude)"), URLQueryItem(name: "q", value: String(localized: "Foto"))]
        if let url = link?.url { openURL(url) }
    }

    private static func albumTitles(_ asset: PHAsset) -> [String] {
        var titles: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil).enumerateObjects { album, _, _ in
            if let title = album.localizedTitle { titles.append(title) }
        }
        return titles
    }
}

nonisolated struct FileFacts: Sendable {
    let name: String
    var bytes: Int?
    var camera: String?

    @concurrent
    static func load(_ asset: PHAsset) async -> FileFacts {
        let name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? String(localized: "Unbekannt")
        guard asset.mediaType == .image else { return FileFacts(name: name) }
        // Only what is already on the device, opening the details must not download originals.
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        let data: Data? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { @Sendable data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return FileFacts(name: name) }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let tiff = properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        return FileFacts(name: name, bytes: data.count, camera: tiff?[kCGImagePropertyTIFFModel] as? String)
    }
}
