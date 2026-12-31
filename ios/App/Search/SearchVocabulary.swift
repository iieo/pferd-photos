import Foundation

/// The people, places and motifs of the own photos, without anything that is in a locked album.
nonisolated struct SearchVocabulary: Sendable {
    var people: [SearchName] = []
    var places: [SearchName] = []
    private var towns: [String] = []
    private var motifs: [String] = []

    /// Motifs somebody would look for. Most of what is recognized is as general as "outdoor".
    private static let worthShowing = [
        "beach", "dog", "cat", "sunset_sunrise", "snow", "mountain", "cake", "flower", "forest", "lake", "bicycle", "horse", "concert", "birthday_cake", "christmas_tree", "boat", "castle", "wedding", "fireworks", "waterfall", "rainbow", "coffee", "bridge", "garden",
    ]

    @MainActor
    static func load() async -> SearchVocabulary {
        await LockedAlbums.shared.ready()
        let locked = LockedAlbums.shared.photos
        let named = FacePeople.shared.named.compactMap { person in person.name.map { (person.id, $0) } }
        return await make(named, places: NoteBook.shared.placeCounts(without: locked), motifs: NoteBook.shared.motifCounts(without: locked), isGerman: Bundle.main.preferredLocalizations.first == "de")
    }

    @concurrent
    private static func make(_ named: [(String, String)], places: [String: Int], motifs: [String: Int], isGerman: Bool) async -> SearchVocabulary {
        var vocabulary = SearchVocabulary()
        vocabulary.people = named.map(person)
        vocabulary.places = Places.shared.names(in: places, isGerman: isGerman)
        vocabulary.towns = Array(Places.shared.towns(in: places, isGerman: isGerman).prefix(2))
        vocabulary.motifs = worthShowing.filter { motifs[$0, default: 0] > 2 }.sorted { motifs[$0, default: 0] > motifs[$1, default: 0] }.prefix(2).map { name(ofMotif: $0, isGerman: isGerman) }
        return vocabulary
    }

    /// Found by the whole name and by each part of it.
    static func person(_ id: String, _ name: String) -> SearchName {
        let folded = SearchWords.fold(name).trimmingCharacters(in: .whitespaces)
        let parts = folded.split(separator: " ").map(String.init).filter { $0.count > 1 && !SearchWords.filler.contains($0) }
        return SearchName(label: name, names: Set(parts + [folded]).subtracting([""]), ids: [id])
    }

    private static func name(ofMotif identifier: String, isGerman: Bool) -> String {
        if isGerman, let word = SearchWords.german[identifier]?.split(separator: " ").first { return String(word) }
        return identifier.split(separator: "_").first.map { $0.capitalized } ?? identifier
    }

    /// Searches that could find something in these photos, whether they really do has to be looked up.
    func ideas(lastYear: Int) -> [String] {
        let person = people.first.map { $0.label.split(separator: " ").first.map(String.init) ?? $0.label }
        var ideas: [String] = []
        if let motif = motifs.first, let town = towns.first { ideas.append(String(localized: "\(motif) in \(town)")) }
        if let person { ideas.append(String(localized: "\(person) im Sommer \(String(lastYear))")) }
        ideas += [motifs.first, person, towns.first].compactMap(\.self)
        ideas.append(String(localized: "Sommer \(String(lastYear))"))
        ideas += [motifs.dropFirst().first, towns.dropFirst().first].compactMap(\.self)
        return ideas.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}
