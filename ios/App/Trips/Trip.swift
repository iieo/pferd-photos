import CoreLocation
import Photos
import PhotoClient

/// Several days far from the usual places, found only from the photos on this device.
nonisolated struct Trip: Sendable, Equatable, Identifiable {
    /// Photos with a place, newest first.
    var ids: [String]
    var start: Date
    var end: Date
    /// From the names of towns in the app. `nil` far from everything.
    var place: String?
    var cover: PhotoItem?
    var id: Date { start }

    /// With its month, so that two trips to one town have different names.
    var title: String {
        let month = start.formatted(.dateTime.month(.wide).year())
        return place.map { String(localized: "\($0), \(month)") } ?? String(localized: "Reise im \(month)")
    }
}

nonisolated struct PlacedPhoto: Sendable {
    let id: String
    let date: Date
    let latitude: Double
    let longitude: Double
}

nonisolated enum TripFinder {
    /// Closer than this is an outing.
    static let farKilometers = 80.0
    /// A place with photos from this many different months is part of everyday life, such as home, work or the parents.
    static let usualMonths = 4
    /// Without some days at usual places nobody knows where home is.
    static let neededUsualDays = 8
    static let neededPhotos = 10
    /// Longer is moving, not travelling.
    static let longestDays = 60
    static let longestGapDays = 4.0
    /// Only a trip that just ended is suggested.
    static let newestDays = 45

    /// The latest trip that has ended. `photos` in any order.
    static func latest(_ photos: [PlacedPhoto], now: Date = .now, calendar: Calendar = .current) -> [PlacedPhoto]? {
        let year = photos.filter { $0.date > now.addingTimeInterval(-400 * 86400) && $0.date <= now }.sorted { $0.date < $1.date }
        let usual = usualCells(year, calendar)
        let isHome = year.map { photo in isNear(usual, photo) }
        let homeDays = Set(zip(year, isHome).filter(\.1).map { calendar.startOfDay(for: $0.0.date) })
        guard homeDays.count >= neededUsualDays else { return nil }

        var runs: [[PlacedPhoto]] = []
        var hasReturned: [Bool] = []
        var run: [PlacedPhoto] = []
        func close(_ returned: Bool) {
            if !run.isEmpty { runs.append(run); hasReturned.append(returned) }
            run = []
        }
        for (photo, home) in zip(year, isHome) {
            if home { close(true); continue }
            if let last = run.last, photo.date.timeIntervalSince(last.date) > longestGapDays * 86400 { close(true) }
            run.append(photo)
        }
        close(false)
        for (run, returned) in zip(runs, hasReturned).reversed() {
            guard let first = run.first, let last = run.last else { continue }
            guard now.timeIntervalSince(last.date) < Double(newestDays) * 86400 else { return nil }
            // Still under way as long as nothing says otherwise.
            guard returned || now.timeIntervalSince(last.date) > 3 * 86400 else { continue }
            let days = Set(run.map { calendar.startOfDay(for: $0.date) })
            guard days.count >= 2, run.count >= neededPhotos, last.date.timeIntervalSince(first.date) < Double(longestDays) * 86400 else { continue }
            return run
        }
        return nil
    }

    // MARK: Usual places

    /// About 28 kilometers from south to north.
    private static let cellDegrees = 0.25

    private struct Cell: Hashable {
        let row: Int
        let column: Int
    }

    private static func cell(_ photo: PlacedPhoto) -> Cell { Cell(row: Int((photo.latitude / cellDegrees).rounded(.down)), column: Int((photo.longitude / cellDegrees).rounded(.down))) }

    private static func usualCells(_ photos: [PlacedPhoto], _ calendar: Calendar) -> [PlacedPhoto] {
        var days: [Cell: Set<Date>] = [:]
        var samples: [Cell: PlacedPhoto] = [:]
        for photo in photos {
            let cell = cell(photo)
            days[cell, default: []].insert(calendar.startOfDay(for: photo.date))
            samples[cell] = photo
        }
        return days.compactMap { cell, own in
            // Home can lie on the border between two cells.
            var all = own
            for row in -1...1 { for column in -1...1 { all.formUnion(days[Cell(row: cell.row + row, column: cell.column + column)] ?? []) } }
            let months = Set(all.map { calendar.dateComponents([.year, .month], from: $0) })
            return months.count >= usualMonths ? samples[cell] : nil
        }
    }

    private static func isNear(_ usual: [PlacedPhoto], _ photo: PlacedPhoto) -> Bool {
        usual.contains { distance($0, photo) < farKilometers }
    }

    static func distance(_ one: PlacedPhoto, _ other: PlacedPhoto) -> Double {
        var across = abs(one.longitude - other.longitude)
        if across > 180 { across = 360 - across }
        return hypot((one.latitude - other.latitude) * 111, across * 111 * cos((one.latitude + other.latitude) / 2 * .pi / 180))
    }

    // MARK: Name

    /// The town where most photos were taken, or the region or the country when the trip led through many.
    static func name(of photos: [PlacedPhoto], isGerman: Bool) -> String? {
        let found = photos.compactMap { Places.shared.nearest(latitude: $0.latitude, longitude: $0.longitude) }
        guard found.count * 2 >= photos.count else { return nil }
        func most(_ names: [String]) -> String? {
            guard let top = Dictionary(grouping: names, by: \.self).max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) }), top.value.count * 10 >= found.count * 6 else { return nil }
            return top.key
        }
        return most(found.map { $0.town(isGerman: isGerman) }) ?? most(found.map(\.region).filter { !$0.isEmpty }) ?? most(found.compactMap { $0.country(isGerman: isGerman) })
    }
}

/// Trips the person has answered, one way or the other. Only their days, no places.
nonisolated enum TripAnswers {
    static let key = "answeredTrips"

    static func isAnswered(_ start: Date, _ end: Date, _ defaults: UserDefaults = .standard) -> Bool {
        spans(defaults).contains { $0.first.map { $0 <= end.timeIntervalSince1970 } == true && $0.last.map { $0 >= start.timeIntervalSince1970 } == true }
    }

    static func answer(_ trip: Trip, _ defaults: UserDefaults = .standard) {
        let start = Calendar.current.startOfDay(for: trip.start), end = Calendar.current.startOfDay(for: trip.end).addingTimeInterval(86400)
        // Older ones are not suggested anymore anyway.
        defaults.set((spans(defaults) + [[start.timeIntervalSince1970, end.timeIntervalSince1970]]).suffix(20).map(\.self), forKey: key)
    }

    private static func spans(_ defaults: UserDefaults) -> [[Double]] { defaults.array(forKey: key) as? [[Double]] ?? [] }
}

extension Trip {
    static let settingKey = "tripsInOverview"

    /// The one suggestion there is right now.
    static func suggestion(_ library: PhotoLibrary) async -> Trip? {
        guard UserDefaults.standard.object(forKey: settingKey) == nil || UserDefaults.standard.bool(forKey: settingKey), library.timeline != nil else { return nil }
        await LockedAlbums.shared.ready()
        // The own list already leaves out what is archived or locked.
        let list = await library.list(.search(SearchQuery(dates: [Date.now.addingTimeInterval(-400 * 86400)..<Date.now.addingTimeInterval(86400)], leavesOutArchive: true)))
        let locked = LockedAlbums.shared.photos
        return await find(in: list, without: locked)
    }

    @concurrent
    private nonisolated static func find(in list: PhotoList, without locked: Set<String>) async -> Trip? {
        var photos: [PlacedPhoto] = []
        var backup: [String: BackupPhoto] = [:]
        for index in 0..<list.count {
            if Task.isCancelled { return nil }
            let item = list.item(at: index)
            guard !locked.contains(item.id) else { continue }
            switch item {
            case .device(let asset):
                guard let date = asset.creationDate, let place = asset.location?.coordinate, CLLocationCoordinate2DIsValid(place), place.latitude != 0 || place.longitude != 0 else { continue }
                photos.append(PlacedPhoto(id: item.id, date: date, latitude: place.latitude, longitude: place.longitude))
            case .backup(let photo): backup[photo.fileID] = photo
            }
        }
        if !backup.isEmpty, let places = try? await Account.shared.openSession()?.locations() {
            for place in places {
                guard let photo = backup[place.fileId] else { continue }
                photos.append(PlacedPhoto(id: PhotoItem.backup(photo).id, date: photo.date, latitude: place.location.lat, longitude: place.location.lon))
            }
        }
        guard let run = TripFinder.latest(photos), let first = run.first, let last = run.last, !TripAnswers.isAnswered(first.date, last.date) else { return nil }
        let isGerman = Bundle.main.preferredLocalizations.first == "de"
        let middle = run[run.count / 2].id
        let cover = PhotoSource.items(ids: [middle]).fetch().firstObject.map(PhotoItem.device) ?? backup[String(middle.dropFirst(PhotoItem.backupPrefix.count))].map(PhotoItem.backup)
        return Trip(ids: run.reversed().map(\.id), start: first.date, end: last.date, place: TripFinder.name(of: run, isGerman: isGerman), cover: cover)
    }
}
