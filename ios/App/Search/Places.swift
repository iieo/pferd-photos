import Foundation

/// Names of places without asking anybody: the towns of Natural Earth, a public domain data set, are part of the app.
nonisolated struct Places: Sendable {
    static let shared = Places()

    private struct Town {
        let latitude: Double
        let longitude: Double
        let country: String
        let region: String
        let names: String
    }

    private static let farthestKilometers = 60.0
    /// Sorted by latitude.
    private let towns: [Town]

    private init() {
        towns = SearchWords.lines(of: "Places").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 5, let latitude = Double(parts[0]), let longitude = Double(parts[1]) else { return nil }
            return Town(latitude: latitude, longitude: longitude, country: String(parts[2]), region: String(parts[3]), names: String(parts[4]))
        }
    }

    /// Everything the place could be searched by: the nearest town in both languages, its region and its country.
    func words(latitude: Double, longitude: Double) -> String? {
        let degrees = Self.farthestKilometers / 111
        var low = 0, high = towns.count
        while low < high {
            let middle = (low + high) / 2
            if towns[middle].latitude < latitude - degrees { low = middle + 1 } else { high = middle }
        }
        var best: (town: Town, distance: Double)?
        let narrowing = cos(latitude * .pi / 180)
        for town in towns[low...] {
            guard town.latitude <= latitude + degrees else { break }
            var across = abs(town.longitude - longitude)
            if across > 180 { across = 360 - across }
            let distance = hypot((town.latitude - latitude) * 111, across * 111 * narrowing)
            if distance <= Self.farthestKilometers, distance < best?.distance ?? .infinity { best = (town, distance) }
        }
        guard let town = best?.town else { return nil }
        let countries = town.country.isEmpty ? [] : ["de", "en"].compactMap { Locale(identifier: $0).localizedString(forRegionCode: town.country) }
        return ([town.names, town.region] + countries).joined(separator: " ")
    }
}
