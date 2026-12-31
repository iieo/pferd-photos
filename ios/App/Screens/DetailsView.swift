import CoreLocation
import PhotoClient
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("infoShowsAll") private var showsAll = false
    @State private var loaded: Facts?
    /// The photo whose faces are known.
    @State private var facesOf: String?
    /// The photo that has waited long enough for the server.
    @State private var lateFor: String?
    @State private var height = Self.lastHeight
    private static var lastHeight: CGFloat = 180
    private let text = FactText()

    private struct Facts {
        let id: String
        var file = FileFacts()
        var kept = KeptFacts()
        var albums: [String] = []
        var place: PlaceFacts?
        var groups: [FactGroup] = []
    }

    /// Never what belongs to the photo before.
    private var facts: Facts? { loaded?.id == item.id ? loaded : nil }
    /// Everything appears at once, until then the list stays as tall as it was.
    private var isShown: Bool { facts != nil && facesOf == item.id || lateFor == item.id }

    var body: some View {
        VStack(spacing: 0) {
            fact(item.isVideo ? "video" : "photo", name, Text(measures), copies: facts?.file.name)
                .accessibilityIdentifier("info-file")
            if isShown, let caption = facts?.file.caption {
                Line()
                fact("text.alignleft", caption, Text("Beschreibung"), copies: caption)
            }
            if isShown, let camera {
                Line()
                fact("camera", camera.name, camera.note, copies: camera.name).accessibilityIdentifier("info-camera")
            }
            FacePhotoRow(item: item) { [id = item.id] in facesOf = id }
                .frame(maxHeight: isShown ? nil : 0, alignment: .top)
                .clipped()
                .allowsHitTesting(isShown)
                .accessibilityHidden(!isShown)
            if isShown, let place = facts?.place {
                Line()
                Button { openMap(place) } label: {
                    fact("mappin.and.ellipse", place.name ?? String(localized: "In Apple Karten öffnen"), Text(verbatim: [text.coordinates(place.coordinate), place.meters.flatMap(text.height)].compactMap { $0 }.joined(separator: "   ")), leadsOut: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Öffnet Apple Karten")
                .contextMenu { copyButton([place.name, text.coordinates(place.coordinate)].compactMap { $0 }.joined(separator: "\n")) }
                .accessibilityIdentifier("info-place")
            }
            storage
            if isShown, let albums = facts?.albums, !albums.isEmpty {
                Line()
                fact("rectangle.stack", albums.formatted(), Text("Alben"))
            }
            if isShown, let groups = facts?.groups, !groups.isEmpty { everything(groups) }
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

    // MARK: Loading

    private func load() async {
        var new = Facts(id: item.id)
        // What is on this device does not wait for the account.
        let session = item.asset == nil ? await account.openSession() : account.session
        var details: FileDetails?
        if let file = account.fileID(item) { details = try? await session?.file(id: file) }
        switch item {
        case .device(let asset):
            let found = await DetailsLoad.facts(of: asset)
            (new.file, new.kept) = (found.file, found.kept)
            if new.file.caption == nil { new.file.caption = Clean.caption(details?.caption) }
            new.albums = Self.albumTitles(asset)
            new.place = asset.location.flatMap { PlaceFacts(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude, meters: $0.verticalAccuracy > 0 ? $0.altitude : nil) }
        case .backup(let photo):
            guard let details else { break }
            let found = DetailsLoad.facts(of: details)
            (new.file, new.kept) = (found.file, found.kept)
            new.albums = account.snapshot?.albums.filter { details.albumIds.contains($0.id) }.map(\.title) ?? []
            new.place = details.location.flatMap { PlaceFacts(latitude: $0.lat, longitude: $0.lon, meters: $0.alt, name: $0.place) }
            if !photo.isOwn {
                new.kept.sharedBy = account.snapshot?.albums.lazy.filter { details.albumIds.contains($0.id) }.flatMap(\.people).first { $0.accountId == details.ownerId }.map(account.name)
            }
        }
        if let details, item.isOwn, isSaved {
            new.kept.server = server
            new.kept.saved = details.uploadedAt > 0 ? Date(milliseconds: details.uploadedAt) : nil
        }
        new.place = await new.place?.named(isGerman: Bundle.main.preferredLocalizations.first == "de")
        // Without its details nothing is known about a photo of the backup.
        if item.asset != nil || details != nil { new.groups = text.groups(new.file, new.kept, isVideo: item.isVideo) }
        if !Task.isCancelled { loaded = new }
    }

    // MARK: The most important

    private var name: String {
        if let name = facts?.file.name { return name }
        guard isShown else { return " " }
        return item.isVideo ? String(localized: "Video") : String(localized: "Foto")
    }

    private var measures: String {
        var parts = ["\(item.pixels.width) × \(item.pixels.height)"]
        if item.isVideo { parts.append(DateText.duration(item.duration)) } else if let size = text.megapixels(item.pixels.width, item.pixels.height) { parts.append(size) }
        if let bytes = facts?.file.bytes { parts.append(text.bytes(bytes)) }
        if let format = facts?.file.format { parts.append(format) }
        return parts.joined(separator: "   ")
    }

    private var camera: (name: String, note: Text)? {
        guard let file = facts?.file else { return nil }
        let lens = FactText.lens(file.lens, model: file.model)
        guard let shot = text.shot(file) else { return FactText.camera(make: file.make, model: file.model).map { ($0, lens.map { Text(verbatim: $0) } ?? Text("Kamera")) } }
        return (FactText.camera(make: file.make, model: file.model) ?? lens ?? String(localized: "Kamera"), Text(verbatim: shot.shown).accessibilityLabel(Text(verbatim: shot.spoken)))
    }

    /// Without "https://", which says nothing about the place.
    private var server: String? {
        guard let url = URL(string: account.serverURL), let host = url.host() else { return nil }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    private var isSaved: Bool {
        guard let asset = item.asset else { return true }
        return account.fileID(item) != nil && !engine.unsaved.contains(asset.localIdentifier) && !engine.leftOut.contains(asset.localIdentifier)
    }

    @ViewBuilder
    private var storage: some View {
        let isInCloud = facts?.kept.isInCloud == true
        switch item {
        case .backup(let photo) where !photo.isOwn:
            Line()
            fact("person.2", String(localized: "Aus einem geteilten Album"), facts?.kept.sharedBy.map { Text("Von \($0)") } ?? Text("Gehört einer anderen Person"))
        case .backup:
            Line()
            fact("checkmark.circle", String(localized: "In der Sicherung"), server.map { Text("Nicht auf diesem Gerät, gesichert auf \($0)") } ?? Text("Nicht auf diesem Gerät"))
        case .device(let asset):
            Line()
            if !account.isSignedIn {
                fact(isInCloud ? "icloud" : "iphone", isInCloud ? String(localized: "In iCloud") : String(localized: "Auf diesem Gerät"), isInCloud ? Text("Hier liegt nur eine kleinere Fassung") : Text("Speicherort"))
            } else if engine.leftOut.contains(asset.localIdentifier) {
                Button { actions.saveAgain(asset) } label: {
                    fact("arrow.up.circle", String(localized: "Wieder sichern"), Text("Die Kopie in der Sicherung wurde gelöscht"))
                }
                .buttonStyle(.plain)
            } else if isSaved {
                fact("checkmark.circle", isInCloud ? String(localized: "In iCloud und in der Sicherung") : String(localized: "Auf diesem Gerät und in der Sicherung"), server.map { Text("Gesichert auf \($0)") } ?? Text("Gesichert"))
            } else {
                fact("arrow.up.circle", isInCloud ? String(localized: "Nur in iCloud") : String(localized: "Nur auf diesem Gerät"), isChosen(asset) ? Text("Noch nicht gesichert") : Text("Gehört nicht zu dem, was gesichert wird"))
            }
        }
    }

    /// `true` as long as that is not known.
    private func isChosen(_ asset: PHAsset) -> Bool {
        let settings = engine.settings
        guard settings.isOn, engine.status != .checking, settings.albums != nil || !settings.savesEveryKind else { return true }
        return engine.unsaved.contains(asset.localIdentifier)
    }

    private func fact(_ icon: String, _ value: String, _ note: Text, leadsOut: Bool = false, copies: String? = nil) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.brand(16, .medium)).multilineTextAlignment(.leading)
                note.font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).multilineTextAlignment(.leading)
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
        .modifier(Copyable(text: copies))
    }

    // MARK: Everything else

    @ViewBuilder
    private func everything(_ groups: [FactGroup]) -> some View {
        Line()
        Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { showsAll.toggle() } } label: {
            HStack(spacing: 14) {
                Image(systemName: "list.bullet").font(.system(size: 18, weight: .medium)).frame(width: 24)
                Text("Alle Angaben").font(.brand(16, .medium))
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).rotationEffect(.degrees(showsAll ? 180 : 0))
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Alle Angaben")
        .accessibilityValue(showsAll ? Text("Ausgeklappt") : Text("Eingeklappt"))
        .accessibilityIdentifier("info-all")
        if showsAll {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 0) {
                    Text(group.title).font(.brand(15, .semibold)).accessibilityAddTraits(.isHeader).padding(.top, 10).padding(.bottom, 4)
                    ForEach(group.facts) { line($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .transition(.opacity)
            }
        }
    }

    private func line(_ fact: Fact) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 1)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        return layout {
            Text(fact.label).foregroundStyle(Theme.muted)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Text(fact.value).multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing).layoutPriority(1)
        }
        .font(.brand(15))
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: fact.label))
        .accessibilityValue(Text(verbatim: fact.spoken ?? fact.value))
        .modifier(Copyable(text: fact.value))
    }

    private func openMap(_ place: PlaceFacts) {
        var link = URLComponents(string: "https://maps.apple.com/")
        link?.queryItems = [URLQueryItem(name: "ll", value: "\(place.latitude),\(place.longitude)"), URLQueryItem(name: "q", value: String(localized: "Foto"))]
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

/// Holding a line offers its words to copy.
private struct Copyable: ViewModifier {
    let text: String?

    func body(content: Content) -> some View { content.contextMenu { if let text { copyButton(text) } } }
}

private func copyButton(_ text: String) -> some View {
    Button("Kopieren", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
}
