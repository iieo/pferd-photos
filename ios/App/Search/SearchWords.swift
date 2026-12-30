import Foundation

/// Turns what is known about a photo and what somebody types into comparable words, in German and English.
nonisolated enum SearchWords {
    /// Lower case without accents, only letters and digits, words separated and surrounded by one space.
    static func fold(_ text: String) -> String {
        let plain = text.replacing("ß", with: "ss").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en"))
        return " " + plain.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
    }

    /// Without the ending of a plural or a case, so "Hunde" also finds "Hund".
    static func stem(_ word: String) -> String? {
        for ending in ["ern", "en", "er", "es", "em", "e", "n", "s"] where word.count - ending.count >= 3 && word.hasSuffix(ending) {
            return String(word.dropLast(ending.count))
        }
        return nil
    }

    /// Words from four letters on also match the beginning of longer ones.
    static func pattern(_ word: String) -> String { word.count >= 4 ? " " + word : " " + word + " " }

    static func motif(_ identifier: String) -> String { (german[identifier] ?? "") + " " + identifier }

    /// Apple's names of motifs with their German words.
    static let german: [String: String] = {
        var words: [String: String] = [:]
        for line in lines(of: "Motifs") {
            let parts = line.split(separator: "\t")
            if parts.count == 2 { words[String(parts[0])] = String(parts[1]) }
        }
        return words
    }()

    static func lines(of resource: String) -> [Substring] {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "tsv"), let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n")
    }

    /// Said along with a search without meaning anything for it.
    static let filler: Set<String> = [
        "in", "im", "am", "an", "auf", "aus", "bei", "beim", "mit", "und", "von", "vom", "der", "die", "das", "den", "dem", "ein", "eine", "einem", "einer", "mein", "meine", "alle",
        "the", "a", "at", "on", "of", "with", "and", "from", "my", "all", "near", "foto", "fotos", "bild", "bilder", "photo", "photos", "picture", "pictures",
    ]
}
