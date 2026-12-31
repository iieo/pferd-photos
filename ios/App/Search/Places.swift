import Foundation

/// Names of places without asking anybody: the towns of Natural Earth, a public domain data set, are part of the app.
nonisolated struct Places: Sendable {
    static let shared = Places()

    struct Town: Sendable {
        let latitude: Double
        let longitude: Double
        /// Two letters.
        let country: String
        let region: String
        /// German and English with a slash between them, once when both are the same.
        let names: String

        func town(isGerman: Bool) -> String {
            let both = names.split(separator: "/").map(String.init)
            return (isGerman ? both.first : both.last) ?? names
        }

        func country(isGerman: Bool) -> String? { country.isEmpty ? nil : Locale(identifier: isGerman ? "de" : "en").localizedString(forRegionCode: country) }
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

    func nearest(latitude: Double, longitude: Double) -> Town? {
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
        return best?.town
    }

    /// Everything the place could be searched by: the nearest town in both languages, its region and its country.
    func words(latitude: Double, longitude: Double) -> String? { nearest(latitude: latitude, longitude: longitude).map { Self.words($0, Self.countries($0.country)) } }

    private static func words(_ town: Town, _ countries: [String]) -> String { ([town.names, town.region] + countries).joined(separator: " ") }

    /// In German and in English.
    private static func countries(_ code: String) -> [String] { code.isEmpty ? [] : ["de", "en"].compactMap { Locale(identifier: $0).localizedString(forRegionCode: code) } }

    /// What people say instead of the name that countries and regions have here.
    private static let nicknames = [
        "US": ["usa", "amerika", "america", "staaten"], "GB": ["uk", "england", "grossbritannien", "great britain", "britain"], "NL": ["holland"], "CZ": ["tschechei", "czech republic"], "AE": ["emirate", "emirates", "uae"], "TR": ["turkey"],
        "Bayern": ["bavaria"], "Sachsen": ["saxony"], "Tirol": ["tyrol"], "Toscana": ["toskana", "tuscany"], "Sicily": ["sizilien"], "Cataluña": ["katalonien", "catalonia"], "Andalucía": ["andalusien", "andalusia"],
    ]

    /// The names of all towns, regions and countries in `found`, which are the words of photos. The most frequent ones first.
    func names(in found: [String: Int], isGerman: Bool) -> [SearchName] {
        var countries: [String: [String]] = [:], names: [String: SearchName] = [:], counts: [String: Int] = [:]
        for town in towns {
            let both = countries[town.country] ?? Self.countries(town.country)
            countries[town.country] = both
            let words = Self.words(town, both)
            guard let count = found[words] else { continue }
            func add(_ all: [String], others: [String] = []) {
                guard let label = isGerman ? all.first : all.last, !label.isEmpty else { return }
                let folded = all.map { SearchWords.fold($0).trimmingCharacters(in: .whitespaces) }.filter { $0.count > 2 }
                guard !folded.isEmpty else { return }
                if names[label]?.ids.contains(words) != true { counts[label, default: 0] += count }
                names[label, default: SearchName(label: label, names: [], ids: [])].names.formUnion(folded + others)
                names[label]?.ids.insert(words)
            }
            add(town.names.split(separator: "/").map(String.init))
            add([town.region], others: Self.nicknames[town.region] ?? [])
            add(both, others: Self.nicknames[town.country] ?? [])
        }
        return names.values.sorted { (counts[$1.label] ?? 0, $0.label) < (counts[$0.label] ?? 0, $1.label) }
    }

    func towns(in found: [String: Int], isGerman: Bool) -> [String] {
        var counts: [String: Int] = [:], countries: [String: [String]] = [:], seen: Set<String> = []
        for town in towns {
            let both = countries[town.country] ?? Self.countries(town.country)
            countries[town.country] = both
            let words = Self.words(town, both)
            if let count = found[words], seen.insert(words).inserted { counts[town.town(isGerman: isGerman), default: 0] += count }
        }
        return counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
    }
}
