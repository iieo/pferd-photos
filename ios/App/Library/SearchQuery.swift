import Foundation
import Photos

/// What a typed search means for the photo library. Runs entirely on the device.
nonisolated struct SearchQuery: Hashable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case videos, selfies, live, portraits, panoramas, longExposures, timelapses, slowMotion, cinematic, spatial, bursts, animated, raw, screenshots, screenRecordings, favorites

        /// Everything but favorites, in the order in which it is offered.
        static let media = allCases.filter { $0 != .favorites }

        var label: String {
            switch self {
            case .videos: String(localized: "Videos")
            case .selfies: String(localized: "Selfies")
            case .portraits: String(localized: "Porträts")
            case .longExposures: String(localized: "Langzeitbelichtungen")
            case .timelapses: String(localized: "Zeitraffer")
            case .slowMotion: String(localized: "Zeitlupe")
            case .cinematic: String(localized: "Kinomodus")
            case .spatial: String(localized: "Räumlich")
            case .bursts: String(localized: "Serien")
            case .animated: String(localized: "Animiert")
            case .raw: String(localized: "RAW")
            case .screenshots: String(localized: "Bildschirmfotos")
            case .screenRecordings: String(localized: "Bildschirmaufnahmen")
            case .live: String(localized: "Live Photos")
            case .panoramas: String(localized: "Panoramen")
            case .favorites: String(localized: "Favoriten")
            }
        }

        var icon: String {
            switch self {
            case .videos: "video"
            case .selfies: "person.crop.square"
            case .live: "livephoto"
            case .portraits: "f.cursive"
            case .panoramas: "pano"
            case .longExposures: "plusminus.circle"
            case .timelapses: "timelapse"
            case .slowMotion: "slowmo"
            case .cinematic: "movieclapper"
            case .spatial: "cube"
            case .bursts: "square.stack.3d.down.right"
            case .animated: "square.stack.3d.forward.dottedline"
            case .raw: "camera.aperture"
            case .screenshots: "camera.viewfinder"
            case .screenRecordings: "record.circle"
            case .favorites: "heart"
            }
        }

        /// Kept by iOS, because no key of a photo says it reliably.
        fileprivate var album: PHAssetCollectionSubtype? {
            switch self {
            case .selfies: .smartAlbumSelfPortraits
            case .portraits: .smartAlbumDepthEffect
            case .longExposures: .smartAlbumLongExposures
            case .timelapses: .smartAlbumTimelapses
            case .slowMotion: .smartAlbumSlomoVideos
            case .cinematic: .smartAlbumCinematic
            case .spatial: .smartAlbumSpatial
            case .bursts: .smartAlbumBursts
            case .animated: .smartAlbumAnimated
            case .raw: .smartAlbumRAW
            case .videos, .live, .panoramas, .screenshots, .screenRecordings, .favorites: nil
            }
        }

        /// How the names of such files end, for what is only in the backup.
        var endings: Set<String> {
            switch self {
            case .animated: ["gif"]
            case .raw: ["dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw"]
            default: []
            }
        }
    }

    /// One of them has to fit. Favorites are narrowed down further by the others.
    var kinds: Set<Kind> = []
    /// Half-open date ranges, combined with "or".
    var dates: [Range<Date>] = []
    /// 1 is Sunday.
    var weekdays: Set<Int> = []
    /// Identifiers of people. Somebody of every group has to be on the photo.
    var people: [Set<String>] = []
    /// What `PhotoNote.place` says, one of every group.
    var places: [Set<String>] = []
    /// Everything else, word by word: what may stand in the folded text of a photo.
    var terms: [[String]] = []
    /// The same in the words of the person, for comparing it with the pictures.
    var meaning = ""
    /// Other ways to understand what was typed. Their photos are found as well.
    var others: [SearchQuery] = []
    /// Asked for on its own, never understood from what was typed.
    var topic: SearchTopic?
    /// For looking back. A search still finds what was archived.
    var leavesOutArchive = false

    var hasFilters: Bool { !(kinds.isEmpty && dates.isEmpty && weekdays.isEmpty && people.isEmpty && places.isEmpty && topic == nil) }
    var hasWords: Bool { !terms.isEmpty || !meaning.isEmpty }
    var isEmpty: Bool { !hasFilters && !hasWords }
    /// The photo library alone cannot answer it.
    var needsLookup: Bool { hasWords || !others.isEmpty || !weekdays.isEmpty || !people.isEmpty || !places.isEmpty || topic != nil || kinds.contains { !$0.endings.isEmpty } }

    /// Only what was understood for certain, without the words that were not.
    var filtersOnly: SearchQuery {
        var query = self
        (query.terms, query.meaning, query.others) = ([], "", [])
        return query
    }

    private var options: PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = predicate
        return options
    }

    func fetch() -> PHFetchResult<PHAsset> {
        // Nothing typed is understood as one of these kinds, so they always stand alone.
        guard let kind = kinds.first?.album else { return PHAsset.fetchAssets(with: options) }
        guard let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: kind, options: nil).firstObject else { return PHFetchResult() }
        return PHAsset.fetchAssets(in: album, options: options)
    }

    func fetch(among ids: Set<String>) -> PHFetchResult<PHAsset> {
        PHAsset.fetchAssets(withLocalIdentifiers: ids.filter { !$0.hasPrefix(PhotoItem.backupPrefix) }, options: options)
    }

    var predicate: NSPredicate? {
        var parts: [NSPredicate] = []
        if kinds.contains(.favorites) { parts.append(NSPredicate(format: "isFavorite == YES")) }
        // The albums of iOS already narrow down the others, and Photos refuses a predicate that is always true.
        let media: [NSPredicate] = kinds.subtracting([.favorites]).compactMap { kind in
            switch kind {
            case .videos: NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            case .screenshots: Self.subtype(.photoScreenshot)
            case .screenRecordings: Self.subtype(.videoScreenRecording)
            case .live: Self.subtype(.photoLive)
            case .panoramas: Self.subtype(.photoPanorama)
            default: nil
            }
        }
        // Few pictures of a video show what it is about.
        if topic != nil { parts.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)) }
        if !media.isEmpty { parts.append(NSCompoundPredicate(orPredicateWithSubpredicates: media)) }
        if !dates.isEmpty {
            parts.append(NSCompoundPredicate(orPredicateWithSubpredicates: dates.map {
                NSPredicate(format: "creationDate >= %@ AND creationDate < %@", $0.lowerBound as NSDate, $0.upperBound as NSDate)
            }))
        }
        return parts.isEmpty ? nil : NSCompoundPredicate(andPredicateWithSubpredicates: parts)
    }

    /// The backup does not know how most pictures were taken. `named` are those with one of the `endings`.
    func matches(_ photo: BackupPhoto, named: Set<String> = []) -> Bool {
        if topic != nil, photo.isVideo { return false }
        if kinds.contains(.favorites), !photo.isFavorite { return false }
        let media = kinds.subtracting([.favorites])
        let hasKind = media.isEmpty || media.contains { kind in
            switch kind {
            case .videos: photo.isVideo
            case .live: photo.isLive
            case .panoramas: !photo.isVideo && photo.width >= 5000 && Double(photo.width) >= 2.2 * Double(photo.height)
            case .bursts: photo.isBurst
            case .animated, .raw: named.contains(PhotoItem.backup(photo).id)
            default: false
            }
        }
        return hasKind && (dates.isEmpty || dates.contains { $0.contains(photo.date) })
    }

    private static func subtype(_ subtype: PHAssetMediaSubtype) -> NSPredicate {
        NSPredicate(format: "(mediaSubtypes & %d) != 0", subtype.rawValue)
    }
}

nonisolated enum Memories {
    /// Today's date in earlier years, newest first.
    static func ranges(today: Date, years: ClosedRange<Int>, calendar: Calendar) -> [(yearsAgo: Int, range: Range<Date>)] {
        let now = calendar.dateComponents([.year, .month, .day], from: today)
        guard let year = now.year else { return [] }
        return years.reversed().compactMap { candidate in
            guard candidate < year else { return nil }
            let components = DateComponents(year: candidate, month: now.month, day: now.day)
            guard components.isValidDate(in: calendar),
                  let date = calendar.date(from: components),
                  let interval = calendar.dateInterval(of: .day, for: date) else { return nil }
            return (year - candidate, interval.start..<interval.end)
        }
    }
}
