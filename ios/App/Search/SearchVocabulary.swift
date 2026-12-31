import Foundation

/// The people and places of the own photos, without anything that is in a locked album.
nonisolated struct SearchVocabulary: Sendable {
    var people: [SearchName] = []
    var places: [SearchName] = []

    @MainActor
    static func load() async -> SearchVocabulary {
        await LockedAlbums.shared.ready()
        let locked = LockedAlbums.shared.photos
        let named = FacePeople.shared.named.compactMap { person in person.name.map { (person.id, $0) } }
        return await make(named, places: NoteBook.shared.placeCounts(without: locked), isGerman: Bundle.main.preferredLocalizations.first == "de")
    }

    @concurrent
    private static func make(_ named: [(String, String)], places: [String: Int], isGerman: Bool) async -> SearchVocabulary {
        var vocabulary = SearchVocabulary()
        vocabulary.people = named.map(person)
        vocabulary.places = Places.shared.names(in: places, isGerman: isGerman)
        return vocabulary
    }

    /// Found by the whole name and by each part of it.
    static func person(_ id: String, _ name: String) -> SearchName {
        let folded = SearchWords.fold(name).trimmingCharacters(in: .whitespaces)
        let parts = folded.split(separator: " ").map(String.init).filter { $0.count > 1 && !SearchWords.filler.contains($0) }
        return SearchName(label: name, names: Set(parts + [folded]).subtracting([""]), ids: [id])
    }
}
