import MapKit
import Photos
import SwiftUI

struct MapScreen: View {
    @Environment(PhotoLibrary.self) private var library
    @AppStorage("mapAccepted") private var isAccepted = false
    @State private var points: [PhotoPoint]?
    @State private var opened: Group?

    struct Group: Hashable, Identifiable {
        let ids: [String]
        var id: Int { hashValue }
    }

    var body: some View {
        content
            .pageTop("Karte")
            .background(Theme.background.ignoresSafeArea())
            .task(id: isAccepted ? library.revision : -1) {
                guard isAccepted else { return }
                await LockedAlbums.shared.ready()
                points = await PhotoPoint.load(backup: library.backupOnly, without: LockedAlbums.shared.photos)
            }
            .navigationDestination(item: $opened) {
                PhotoListScreen(source: .items(ids: $0.ids), title: String(localized: "An diesem Ort"))
            }
    }

    @ViewBuilder
    private var content: some View {
        if !isAccepted {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Die Karte kommt von Apple").font(.brand(26, .bold, relativeTo: .title)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    Text("Apple sieht, welchen Ausschnitt du dir ansiehst. Deine Fotos bekommt Apple dabei nicht.").font(.brand(17)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    Button("Karte anzeigen") { isAccepted = true }.buttonStyle(PrimaryButtonStyle()).padding(.top, 8)
                }
                .padding(24)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        } else if let points {
            if points.isEmpty {
                EmptyMessage(icon: "map", title: "Keine Orte", message: "Deine Fotos enthalten keinen Aufnahmeort.")
            } else {
                PhotoMap(points: points) { opened = Group(ids: $0) }.ignoresSafeArea(edges: .bottom)
            }
        } else {
            ProgressView()
        }
    }
}

nonisolated final class PhotoPoint: NSObject, MKAnnotation, Sendable {
    let itemID: String
    let coordinate: CLLocationCoordinate2D

    init(itemID: String, coordinate: CLLocationCoordinate2D) {
        self.itemID = itemID
        self.coordinate = coordinate
    }

    @concurrent
    static func load(backup: [BackupPhoto], without locked: Set<String>) async -> [PhotoPoint] {
        var points: [PhotoPoint] = []
        PhotoSource.all.fetch().enumerateObjects { asset, _, _ in
            guard !locked.contains(asset.localIdentifier), let coordinate = asset.location?.coordinate, CLLocationCoordinate2DIsValid(coordinate) else { return }
            points.append(PhotoPoint(itemID: asset.localIdentifier, coordinate: coordinate))
        }
        guard !backup.isEmpty, let places = try? await Account.shared.openSession()?.locations() else { return points }
        let wanted = Set(backup.map(\.fileID).filter { !locked.contains(PhotoItem.backupPrefix + $0) })
        for place in places where wanted.contains(place.fileId) {
            let coordinate = CLLocationCoordinate2D(latitude: place.location.lat, longitude: place.location.lon)
            guard CLLocationCoordinate2DIsValid(coordinate) else { continue }
            points.append(PhotoPoint(itemID: PhotoItem.backupPrefix + place.fileId, coordinate: coordinate))
        }
        return points
    }
}

private struct PhotoMap: UIViewRepresentable {
    let points: [PhotoPoint]
    let onOpen: ([String]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onOpen: onOpen) }

    func makeUIView(context: Context) -> MKMapView {
        let map = FittingMap()
        map.delegate = context.coordinator
        map.preferredConfiguration = MKStandardMapConfiguration(emphasisStyle: .muted)
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "photo")
        map.addAnnotations(points)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onOpen = onOpen
        let shown = map.annotations.compactMap { $0 as? PhotoPoint }
        guard Set(shown.map(\.itemID)) != Set(points.map(\.itemID)) else { return }
        map.removeAnnotations(shown)
        map.addAnnotations(points)
    }

    /// Shows all photos as soon as it has a size, before that the area would be far too large.
    private final class FittingMap: MKMapView {
        private var hasFitted = false

        override func layoutSubviews() {
            super.layoutSubviews()
            let points = annotations.filter { $0 is PhotoPoint }
            guard !hasFitted, bounds.width > 0, bounds.height > 0, !points.isEmpty else { return }
            hasFitted = true
            let area = points.reduce(MKMapRect.null) { $0.union(MKMapRect(origin: MKMapPoint($1.coordinate), size: MKMapSize(width: 1, height: 1))) }
            // Not closer than a few kilometers, also for a single photo.
            let least = 5000 * MKMapPointsPerMeterAtLatitude(points[0].coordinate.latitude)
            setVisibleMapRect(area.insetBy(dx: -max(0, least - area.width) / 2, dy: -max(0, least - area.height) / 2), edgePadding: UIEdgeInsets(top: 60, left: 40, bottom: 60, right: 40), animated: false)
            // An upright screen cannot show the whole world. Then it starts where most photos are.
            guard !visibleMapRect.contains(area) else { return }
            let places = points.map { MKMapPoint($0.coordinate) }
            setCenter(MKMapPoint(x: places.map(\.x).sorted()[places.count / 2], y: places.map(\.y).sorted()[places.count / 2]).coordinate, animated: false)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onOpen: ([String]) -> Void
        init(onOpen: @escaping ([String]) -> Void) { self.onOpen = onOpen }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "photo", for: annotation)
            guard let marker = view as? MKMarkerAnnotationView else { return view }
            marker.markerTintColor = Theme.uiInk
            marker.glyphTintColor = Theme.uiBackground
            if let cluster = annotation as? MKClusterAnnotation {
                marker.glyphText = cluster.memberAnnotations.count.formatted()
                marker.accessibilityLabel = String(localized: "\(cluster.memberAnnotations.count) Fotos")
            } else {
                marker.clusteringIdentifier = "photo"
                marker.glyphImage = UIImage(systemName: "photo")
                marker.accessibilityLabel = String(localized: "Foto")
            }
            marker.titleVisibility = .hidden
            marker.subtitleVisibility = .hidden
            return marker
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: any MKAnnotation) {
            mapView.deselectAnnotation(annotation, animated: false)
            let points = (annotation as? MKClusterAnnotation)?.memberAnnotations ?? [annotation]
            onOpen(points.compactMap { ($0 as? PhotoPoint)?.itemID })
        }
    }
}
