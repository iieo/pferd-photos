import Foundation
import Photos

/// What a typed search means for the photo library. Runs entirely on the device.
nonisolated struct SearchQuery: Hashable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case videos, screenshots, live, panoramas, favorites
    }

    var kinds: Set<Kind> = []
    /// Half-open date ranges, combined with "or".
    var dates: [Range<Date>] = []
    /// Everything else: motifs, text in the picture, places, file names. All of them have to match.
    var terms: [String] = []
    /// For looking back. A search still finds what was archived.
    var leavesOutArchive = false

    var isEmpty: Bool { kinds.isEmpty && dates.isEmpty && terms.isEmpty }

    /// Returns `nil` when nothing is left to search for.
    static func parse(_ text: String, years: ClosedRange<Int>, calendar: Calendar = .current, locale: Locale = .current) -> SearchQuery? {
        let words = text.lowercased(with: locale)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }

        var query = SearchQuery()
        var year: Int?
        var month: Int?
        var day: Int?
        for word in words {
            if let kind = kind(for: word) {
                query.kinds.insert(kind)
            } else if let number = Int(word) {
                if (1800...9999).contains(number), year == nil { year = number }
                else if (1...31).contains(number), day == nil { day = number }
                else { query.terms.append(word) }
            } else if let match = self.month(for: word, calendar: calendar, locale: locale), month == nil {
                month = match
            } else if !SearchWords.filler.contains(word) {
                query.terms += SearchWords.fold(word).split(separator: " ").map(String.init)
            }
        }
        if let number = day, month == nil {
            query.terms.append(String(number))
            day = nil
        }
        if year != nil || month != nil {
            let candidates = year.map { [$0] } ?? Array(years)
            query.dates = candidates.compactMap { range(year: $0, month: month, day: day, calendar: calendar) }
            if query.dates.isEmpty { return nil }
        }
        return query.isEmpty ? nil : query
    }

    func fetch(among ids: Set<String>) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = predicate
        return PHAsset.fetchAssets(withLocalIdentifiers: ids.filter { !$0.hasPrefix(PhotoItem.backupPrefix) }, options: options)
    }

    var predicate: NSPredicate? {
        var parts = kinds.map { kind in
            switch kind {
            case .videos: NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            case .screenshots: Self.subtype(.photoScreenshot)
            case .live: Self.subtype(.photoLive)
            case .panoramas: Self.subtype(.photoPanorama)
            case .favorites: NSPredicate(format: "isFavorite == YES")
            }
        }
        if !dates.isEmpty {
            parts.append(NSCompoundPredicate(orPredicateWithSubpredicates: dates.map {
                NSPredicate(format: "creationDate >= %@ AND creationDate < %@", $0.lowerBound as NSDate, $0.upperBound as NSDate)
            }))
        }
        return parts.isEmpty ? nil : NSCompoundPredicate(andPredicateWithSubpredicates: parts)
    }

    /// The backup does not know which pictures are screenshots.
    func matches(_ photo: BackupPhoto) -> Bool {
        let hasKinds = kinds.allSatisfy { kind in
            switch kind {
            case .videos: photo.isVideo
            case .screenshots: false
            case .live: photo.isLive
            case .panoramas: !photo.isVideo && photo.width >= 5000 && Double(photo.width) >= 2.2 * Double(photo.height)
            case .favorites: photo.isFavorite
            }
        }
        return hasKinds && (dates.isEmpty || dates.contains { $0.contains(photo.date) })
    }

    private static func subtype(_ subtype: PHAssetMediaSubtype) -> NSPredicate {
        NSPredicate(format: "(mediaSubtypes & %d) != 0", subtype.rawValue)
    }

    private static func range(year: Int, month: Int?, day: Int?, calendar: Calendar) -> Range<Date>? {
        let components = DateComponents(year: year, month: month ?? 1, day: day ?? 1)
        guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return nil }
        let unit: Calendar.Component = day != nil ? .day : month != nil ? .month : .year
        return calendar.dateInterval(of: unit, for: date).map { $0.start..<$0.end }
    }

    private static func month(for word: String, calendar: Calendar, locale: Locale) -> Int? {
        guard word.count >= 3 else { return nil }
        var localized = calendar
        localized.locale = locale
        return localized.standaloneMonthSymbols.firstIndex { $0.lowercased(with: locale).hasPrefix(word) }.map { $0 + 1 }
    }

    private static func kind(for word: String) -> Kind? {
        switch word {
        case "video", "videos", "film", "filme": .videos
        case "screenshot", "screenshots", "bildschirmfoto", "bildschirmfotos": .screenshots
        case "live": .live
        case "panorama", "panoramen", "panoramas": .panoramas
        case "favorit", "favoriten", "favorite", "favorites": .favorites
        default: nil
        }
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
