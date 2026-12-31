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

    /// Which motifs a German or English word stands for.
    private static let motifs: [String: Set<String>] = german.keys.reduce(into: [:]) { result, identifier in
        for word in fold(motif(identifier)).split(separator: " ") { result[String(word), default: []].insert(identifier) }
    }

    static func knows(_ word: String) -> Bool { motifs[word] != nil }

    static func isKnownStem(_ word: String) -> Bool { stem(word).map(knows) ?? false }

    /// Everyday words for the same thing that are not in the list of motifs.
    private static let synonyms: [String: [String]] = [
        "sea": ["ocean"], "see": ["lake"], "kid": ["child"], "kids": ["child"], "kinder": ["child"], "puppy": ["dog"], "welpe": ["dog"], "kitty": ["cat"], "bike": ["bicycle"], "bikes": ["bicycle"], "plane": ["airplane"],
        "couch": ["sofa"], "sunrise": ["sunset"], "gebirge": ["mountain"], "berge": ["mountain"], "alpen": ["mountain"], "ship": ["boat", "cruise ship"], "schiff": ["boat", "cruise ship"], "schiffe": ["boat", "cruise ship"],
        "meal": ["food"], "mahlzeit": ["food"], "gericht": ["food"], "bill": ["receipt"], "invoice": ["receipt", "rechnung"], "rechnung": ["receipt", "invoice"], "bon": ["receipt"], "pc": ["computer"], "handy": ["phone"], "telefon": ["phone"], "smartphone": ["phone"],
        "tv": ["television"], "fernseher": ["television"], "photographer": ["camera"], "woods": ["forest"], "baum": ["tree"], "baume": ["tree"], "trees": ["tree"], "geburtstag": ["birthday"], "birthday": ["geburtstag"], "hochzeit": ["wedding"], "graduation": ["abschluss"],
        "ausweis": ["passport"], "reisepass": ["passport"], "fahrkarte": ["ticket"], "eintrittskarte": ["ticket"], "urlaub": ["vacation"], "vacation": ["urlaub"], "holiday": ["urlaub"], "xmas": ["christmas", "weihnachten"],
    ]

    /// What may stand in the folded text of a photo for one word of a search.
    static func patterns(_ word: String) -> [String] {
        var result: [String] = []
        if let meant = motifs[word] {
            // "Küche" is not "Kuchen", although one begins like the other.
            for ending in ["", "s", "e", "n", "en", "er", "es"] where motifs[word + ending].map({ !$0.isDisjoint(with: meant) }) ?? true { result.append(" \(word)\(ending) ") }
        } else {
            result.append(pattern(word))
            if let stem = stem(word) { result.append(knows(stem) ? " \(stem) " : pattern(stem)) }
            if !isKnownStem(word), synonyms[word] == nil, word.count >= 5, !word.contains(where: \.isNumber) {
                let stem = stem(word) ?? word
                result += motifs.keys.filter { isAlmost(word, $0) || isAlmost(stem, $0) }.sorted().map { " \($0) " }
            }
        }
        return result + others(word)
    }

    private static func others(_ word: String) -> [String] { synonyms[word, default: []].map { " \($0) " } }

    /// One letter is wrong, missing, too many or swapped with its neighbour.
    static func isAlmost(_ one: String, _ other: String) -> Bool {
        let a = Array(one.utf8), b = Array(other.utf8)
        guard one != other, min(a.count, b.count) >= 5, abs(a.count - b.count) <= 1 else { return false }
        var start = 0
        while start < min(a.count, b.count), a[start] == b[start] { start += 1 }
        // Short words that begin differently are mostly different words.
        if start == 0, min(a.count, b.count) < 6 { return false }
        if a.count > b.count { return a[(start + 1)...] == b[start...] }
        if a.count < b.count { return a[start...] == b[(start + 1)...] }
        if a[(start + 1)...] == b[(start + 1)...] { return true }
        return start + 1 < a.count && a[start] == b[start + 1] && a[start + 1] == b[start] && a[(start + 2)...] == b[(start + 2)...]
    }

    /// Said along with a search without meaning anything for it.
    static let filler: Set<String> = joining.union([
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einem", "einen", "einer", "eines", "mein", "meine", "meinem", "meinen", "meiner", "unser", "unsere", "unserem", "unseren", "unserer", "alle", "allen", "alles", "ich", "wir", "mir", "uns", "war", "waren", "wo", "was",
        "the", "a", "an", "my", "our", "all", "me", "we", "i", "us", "was", "were", "is", "are", "where", "some", "any", "that", "show", "find", "search", "zeig", "zeige", "such", "suche", "finde",
        "foto", "fotos", "bild", "bilder", "bildern", "aufnahme", "aufnahmen", "photo", "photos", "picture", "pictures", "pic", "pics", "image", "images",
    ])

    /// Leads from one part of a search to the next.
    static let joining: Set<String> = [
        "in", "im", "ins", "am", "an", "ans", "auf", "aus", "bei", "beim", "mit", "und", "oder", "von", "vom", "zu", "zum", "zur", "nach", "seit", "wahrend", "fur",
        "at", "on", "of", "with", "and", "or", "from", "near", "to", "by", "for", "into", "during", "since",
    ]
}
