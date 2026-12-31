import Foundation
import Photos

/// What a typed search means for the photo library. Runs entirely on the device.
nonisolated struct SearchQuery: Hashable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case videos, screenshots, screenRecordings, live, panoramas, favorites

        var label: String {
            switch self {
            case .videos: String(localized: "Videos")
            case .screenshots: String(localized: "Bildschirmfotos")
            case .screenRecordings: String(localized: "Bildschirmaufnahmen")
            case .live: String(localized: "Live Photos")
            case .panoramas: String(localized: "Panoramen")
            case .favorites: String(localized: "Favoriten")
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
    /// For looking back. A search still finds what was archived.
    var leavesOutArchive = false

    var hasFilters: Bool { !(kinds.isEmpty && dates.isEmpty && weekdays.isEmpty && people.isEmpty && places.isEmpty) }
    var hasWords: Bool { !terms.isEmpty || !meaning.isEmpty }
    var isEmpty: Bool { !hasFilters && !hasWords }
    /// The photo library alone cannot answer it.
    var needsLookup: Bool { hasWords || !others.isEmpty || !weekdays.isEmpty || !people.isEmpty || !places.isEmpty }

    /// Only what was understood for certain, without the words that were not.
    var filtersOnly: SearchQuery {
        var query = self
        (query.terms, query.meaning, query.others) = ([], "", [])
        return query
    }

    func fetch(among ids: Set<String>) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = predicate
        return PHAsset.fetchAssets(withLocalIdentifiers: ids.filter { !$0.hasPrefix(PhotoItem.backupPrefix) }, options: options)
    }

    var predicate: NSPredicate? {
        var parts: [NSPredicate] = []
        if kinds.contains(.favorites) { parts.append(NSPredicate(format: "isFavorite == YES")) }
        let media = kinds.subtracting([.favorites]).map { kind in
            switch kind {
            case .videos: NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            case .screenshots: Self.subtype(.photoScreenshot)
            case .screenRecordings: Self.subtype(.videoScreenRecording)
            case .live: Self.subtype(.photoLive)
            case .panoramas: Self.subtype(.photoPanorama)
            case .favorites: NSPredicate(value: true)
            }
        }
        if !media.isEmpty { parts.append(NSCompoundPredicate(orPredicateWithSubpredicates: media)) }
        if !dates.isEmpty {
            parts.append(NSCompoundPredicate(orPredicateWithSubpredicates: dates.map {
                NSPredicate(format: "creationDate >= %@ AND creationDate < %@", $0.lowerBound as NSDate, $0.upperBound as NSDate)
            }))
        }
        return parts.isEmpty ? nil : NSCompoundPredicate(andPredicateWithSubpredicates: parts)
    }

    /// The backup does not know which pictures show a screen.
    func matches(_ photo: BackupPhoto) -> Bool {
        if kinds.contains(.favorites), !photo.isFavorite { return false }
        let media = kinds.subtracting([.favorites])
        let hasKind = media.isEmpty || media.contains { kind in
            switch kind {
            case .videos: photo.isVideo
            case .live: photo.isLive
            case .panoramas: !photo.isVideo && photo.width >= 5000 && Double(photo.width) >= 2.2 * Double(photo.height)
            case .screenshots, .screenRecordings, .favorites: false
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
