import CoreLocation
import ImageIO
import Photos
import SwiftUI

/// The sheet for landscape and very large text, elsewhere the list is pulled up below the photo.
struct DetailsView: View {
    let item: PhotoItem
    let actions: PhotoActions
    var body: some View { SheetPage(title: "Informationen", isLong: true) { DetailsList(item: item, actions: actions) } }
}

struct DetailsList: View {
    let item: PhotoItem
    let actions: PhotoActions
    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine
    @Environment(\.openURL) private var openURL
    @State private var file: FileFacts?
    @State private var albums: [String] = []
    @State private var place: CLLocationCoordinate2D?

    var body: some View {
        VStack(spacing: 0) {
            fact(item.isVideo ? "video" : "photo", file?.name ?? " ", Text(measures))
                .accessibilityIdentifier("info-file")
            backup
            if let camera = file?.camera {
                Line()
                fact("camera", camera, Text("Kamera"))
            }
            if !albums.isEmpty {
                Line()
                fact("rectangle.stack", albums.formatted(), Text("Alben"))
            }
            if let location = place {
                Line()
                Button { openMap(location) } label: {
                    fact("mappin.and.ellipse", String(localized: "In Apple Karten öffnen"), Text(coordinates(location)), leadsOut: true)
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: item) { await load() }
    }

    private func load() async {
        file = nil
        switch item {
        case .device(let asset):
            albums = Self.albumTitles(asset)
            place = asset.location?.coordinate
            let loaded = await FileFacts.load(asset)
            if !Task.isCancelled { file = loaded }
        case .backup(let photo):
            guard let details = try? await account.openSession()?.file(id: photo.fileID), !Task.isCancelled else { return }
            albums = account.snapshot?.albums.filter { details.albumIds.contains($0.id) }.map(\.title) ?? []
            place = details.location.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            file = FileFacts(name: details.name, bytes: details.originalBytes.map { Int(clamping: $0) }, camera: details.camera?.model)
        }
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
        if let bytes = file?.bytes { parts.append(bytes.formatted(.byteCount(style: .file))) }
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
