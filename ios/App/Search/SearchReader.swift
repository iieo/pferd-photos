import Foundation

/// Somebody or some place the photos of this device know.
nonisolated struct SearchName: Hashable, Sendable {
    var label: String
    /// Folded like a search, without spaces around it.
    var names: Set<String>
    /// Identifiers of people, or what `PhotoNote.place` says.
    var ids: Set<String>
}

/// One thing the search was understood as. The person can take it away again.
nonisolated struct SearchPart: Hashable, Sendable, Identifiable {
    enum Kind: Int, Sendable { case time, media, person, place }
    let kind: Kind
    let label: String
    /// The search without it.
    let rest: String
    var id: String { "\(kind) \(label)" }
}

/// What a typed search most likely means. Its `others` make sure that nothing stays hidden.
nonisolated struct SearchRequest: Hashable, Sendable {
    var query: SearchQuery
    var parts: [SearchPart]
}

/// Understands a typed search without asking anybody.
nonisolated struct SearchReader {
    struct Word {
        let text: Substring
        let folded: String
        /// What stands between this word and the one before.
        let before: String
        var number: Int? { Int(folded) }
        /// 14, 14th
        var day: Int? {
            let digits = folded.prefix { $0.isNumber }
            guard digits.count <= 2, digits.endIndex == folded.endIndex || ["st", "nd", "rd", "th"].contains(String(folded[digits.endIndex...])) else { return nil }
            return Int(digits).flatMap { (1...31).contains($0) ? $0 : nil }
        }
    }

    private struct Claim {
        let kind: SearchPart.Kind
        let words: Range<Int>
        var time: SearchTime.Found?
        var media: Set<SearchQuery.Kind> = []
        var name: SearchName?
        /// Then the words are also looked for in another way.
        var isLoose = false
        /// The name of a town can also stand on a sign or in a file name. That is no reason to look for sunsets elsewhere.
        var isAlsoWritten: Bool { kind == .place && !isLoose }
    }

    private static let maximumReadings = 4
    private static let onlyWritten = 9

    var people: [SearchName] = []
    var places: [SearchName] = []
    let years: ClosedRange<Int>
    var now = Date.now
    var calendar = Calendar.current
    var locale = Locale.current

    private var time: SearchTime { SearchTime(calendar: calendar, locale: locale, now: now) }

    /// `nil` when nothing is left to search for.
    func read(_ text: String) -> SearchRequest? {
        let words = Self.words(text)
        guard !words.isEmpty else { return nil }
        var open: [[Int: Int]] = [[:]], seen: Set<[Int: Int]> = [], readings: [SearchQuery] = [], first: [Claim] = []
        while !open.isEmpty, readings.count < Self.maximumReadings {
            // From which kind on a word may be understood.
            let from = open.removeFirst()
            guard seen.insert(from).inserted else { continue }
            let claims = claims(words, from)
            let query = query(text, words, claims, from)
            if seen.count == 1 {
                // February 31 is no photo at all, and not one of the others.
                guard query != nil else { return nil }
                first = claims
            }
            if let query, !readings.contains(query) { readings.append(query) }
            for claim in claims where claim.isLoose || claim.isAlsoWritten {
                var next = from
                for index in claim.words { next[index] = claim.isAlsoWritten ? Self.onlyWritten : claim.kind.rawValue + 1 }
                open.append(next)
            }
        }
        guard var query = readings.first else { return nil }
        query.others = Array(readings.dropFirst())
        return SearchRequest(query: query, parts: parts(text, words, first))
    }

    static func words(_ text: String) -> [Word] {
        var result: [Word] = []
        var end = text.startIndex
        var start: String.Index?
        func close(_ index: String.Index) {
            guard let from = start else { return }
            let word = text[from..<index], folded = SearchWords.fold(String(word)).trimmingCharacters(in: .whitespaces)
            start = nil
            guard !folded.isEmpty else { return }
            // Anna's
            if folded == "s", !result.isEmpty, ["'", "’"].contains(text[end..<from]) { end = index; return }
            result.append(Word(text: word, folded: folded, before: String(text[end..<from])))
            end = index
        }
        for index in text.indices {
            if text[index].isLetter || text[index].isNumber { start = start ?? index } else { close(index) }
        }
        close(text.endIndex)
        return result
    }

    // MARK: Claims

    private func claims(_ words: [Word], _ from: [Int: Int]) -> [Claim] {
        var claims: [Claim] = []
        func isFree(_ range: Range<Int>, _ kind: SearchPart.Kind) -> Bool {
            range.allSatisfy { index in from[index, default: 0] <= kind.rawValue && !claims.contains { $0.words.contains(index) } }
        }
        func look(_ kind: SearchPart.Kind, _ find: (Int) -> Claim?) {
            var index = 0
            while index < words.count {
                if isFree(index..<index + 1, kind), let claim = find(index), isFree(claim.words, kind) { claims.append(claim); index = claim.words.upperBound } else { index += 1 }
            }
        }
        look(.time) { index in
            if let match = time.match(words, at: index) { return Claim(kind: .time, words: index..<index + match.count, time: match.found, isLoose: match.isLoose) }
            guard index == words.count - 1, !SearchWords.knows(words[index].folded), let start = SearchTime.completes(words[index].folded) else { return nil }
            return Claim(kind: .time, words: index..<index + 1, time: .recurring(start), isLoose: true)
        }
        // With a year next to it, May is the month. A feast is looked for in both ways all the same.
        let hasYear = claims.contains { if case .years = $0.time { true } else { false } }
        for index in claims.indices {
            if hasYear, case .recurring(let what) = claims[index].time {
                if case .holiday = what {} else { claims[index].isLoose = false }
            }
            // Unless somebody has that name.
            if people.contains(where: { $0.names.contains(phrase(words, claims[index].words)) }) { claims[index].isLoose = true }
        }
        look(.media) { index in
            for count in [2, 1] where index + count <= words.count {
                let phrase = phrase(words, index..<index + count)
                if let media = Self.media[phrase] { return Claim(kind: .media, words: index..<index + count, media: media, isLoose: phrase == "live") }
            }
            return nil
        }
        look(.person) { name(words, $0, .person, people) }
        joinAlternatives(&claims, words)
        look(.place) { name(words, $0, .place, places) }
        return claims.sorted { $0.words.lowerBound < $1.words.lowerBound }
    }

    private func phrase(_ words: [Word], _ range: Range<Int>) -> String { words[range].map(\.folded).joined(separator: " ") }

    private func name(_ words: [Word], _ index: Int, _ kind: SearchPart.Kind, _ names: [SearchName]) -> Claim? {
        for count in stride(from: min(4, words.count - index), through: 1, by: -1) {
            let range = index..<index + count, phrase = phrase(words, range)
            guard count > 1 || !SearchWords.filler.contains(phrase) else { continue }
            var found = names.filter { $0.names.contains(phrase) }
            // "Frankfurt" for "Frankfurt am Main", "Annas Geburtstag"
            if found.isEmpty, kind == .place, count > 1 || phrase.count >= 5 && !Self.beginnings.contains(phrase) { found = names.filter { $0.names.contains { $0.hasPrefix(phrase + " ") } } }
            if found.isEmpty, kind == .person, count == 1, phrase.count > 3, phrase.hasSuffix("s") { found = names.filter { $0.names.contains(String(phrase.dropLast())) } }
            var isLoose = count == 1 && (SearchWords.knows(phrase) || Self.everyday.contains(phrase))
            if kind == .person, !isLoose { isLoose = count == 1 && places.contains { $0.names.contains(phrase) } }
            if found.isEmpty, phrase.count >= 5, words[range].allSatisfy({ $0.number == nil }), count > 1 || !SearchWords.knows(phrase) && !SearchTime.knows(phrase) && !SearchWords.isKnownStem(phrase) {
                found = names.filter { $0.names.contains { SearchWords.isAlmost(phrase, $0) } }
                isLoose = true
            }
            guard let first = found.first else { continue }
            let all = SearchName(label: found.count == 1 || kind == .place ? first.label : String(words[index].text).capitalized(with: locale), names: [], ids: found.reduce(into: []) { $0.formUnion($1.ids) })
            return Claim(kind: kind, words: range, name: all, isLoose: isLoose)
        }
        return nil
    }

    /// "Anna oder Ben" is one part, "Anna und Ben" are two that both have to be there.
    private func joinAlternatives(_ claims: inout [Claim], _ words: [Word]) {
        for index in words.indices where ["oder", "or"].contains(words[index].folded) {
            guard let one = claims.firstIndex(where: { $0.kind == .person && $0.words.upperBound == index }), let other = claims.firstIndex(where: { $0.kind == .person && $0.words.lowerBound == index + 1 }), let first = claims[one].name, let second = claims[other].name else { continue }
            let label = [first.label, second.label].formatted(.list(type: .or).locale(locale))
            claims[one] = Claim(kind: .person, words: claims[one].words.lowerBound..<claims[other].words.upperBound, name: SearchName(label: label, names: [], ids: first.ids.union(second.ids)), isLoose: claims[one].isLoose || claims[other].isLoose)
            claims.remove(at: other)
        }
    }

    private static let media: [String: Set<SearchQuery.Kind>] = {
        var all: [String: Set<SearchQuery.Kind>] = [:]
        for (kinds, words) in [
            ([.videos], ["video", "videos", "film", "filme", "filmen", "clip", "clips", "movie", "movies", "footage", "recording", "recordings", "videoaufnahme", "videoaufnahmen", "videoclip", "videoclips"]),
            ([.screenshots], ["screenshot", "screenshots", "screen shot", "screen shots", "bildschirmfoto", "bildschirmfotos", "screencap", "screengrab", "bildschirmabzug"]),
            // Both are called like that.
            ([.screenshots, .screenRecordings], ["bildschirmaufnahme", "bildschirmaufnahmen", "screen capture", "screen captures"]),
            ([.screenRecordings], ["screen recording", "screen recordings", "screenrecording", "screenrecordings", "bildschirmvideo", "bildschirmvideos"]),
            ([.live], ["live", "live photo", "live photos", "live foto", "live fotos", "livefoto", "livefotos", "livephoto", "livephotos"]),
            ([.panoramas], ["panorama", "panoramen", "panoramas", "panoramafoto", "panoramafotos", "panoramabild", "panoramabilder", "pano", "panos"]),
            ([.favorites], ["favorit", "favoriten", "favorite", "favorites", "favourite", "favourites", "lieblingsfoto", "lieblingsfotos", "lieblingsbild", "lieblingsbilder"]),
        ] as [(Set<SearchQuery.Kind>, [String])] { for word in words { all[word] = kinds } }
        return all
    }()

    /// First words of many places, which say nothing alone.
    private static let beginnings: Set<String> = ["saint", "sankt", "santa", "santo", "south", "north", "united", "vereinigte", "vereinigtes", "nordrhein", "upper", "lower", "puerto", "great", "grand", "white", "black", "costa", "monte", "villa"]
    /// Towns, regions and names that are also words without being a motif.
    private static let everyday: Set<String> = [
        "nice", "reading", "split", "hof", "halle", "male", "mobile", "most", "orange", "lens", "tours", "cork", "worms", "singen", "wissen", "best", "horn", "man", "bath", "essen", "victoria", "central", "western", "eastern", "northern", "southern", "nord", "sud", "ost", "west", "mark", "will", "ernst", "hope", "joy", "grace", "faith", "bill", "frank",
    ]

    // MARK: Result

    /// Without what was understood in another way, and without small words left over at its edges.
    private func meaning(_ text: String, _ words: [Word], _ claims: [Claim]) -> (text: String, words: [Int]) {
        let claimed = claims.reduce(into: IndexSet()) { $0.insert(integersIn: $1.words) }
        var segments: [[Int]] = [[]]
        for index in words.indices { if claimed.contains(index) { segments.append([]) } else { segments[segments.count - 1].append(index) } }
        for index in segments.indices {
            while let last = segments[index].last, SearchWords.filler.contains(words[last].folded) { segments[index].removeLast() }
            while let first = segments[index].first, SearchWords.filler.contains(words[first].folded) { segments[index].removeFirst() }
        }
        let texts = segments.filter { !$0.isEmpty }.map { String(text[words[$0[0]].text.startIndex..<words[$0[$0.count - 1]].text.endIndex]) }
        return (texts.joined(separator: " "), segments.joined().filter { !SearchWords.filler.contains(words[$0].folded) })
    }

    private func query(_ text: String, _ words: [Word], _ claims: [Claim], _ from: [Int: Int]) -> SearchQuery? {
        var query = SearchQuery()
        let times = claims.compactMap(\.time)
        for case .weekdays(let days) in times { query.weekdays.formUnion(days) }
        let dated = times.filter { if case .weekdays = $0 { false } else { true } }
        if !dated.isEmpty {
            guard let found = time.resolve(dated, years: years) else { return nil }
            query.dates = found.ranges
        }
        for claim in claims {
            if !claim.media.isEmpty { query.kinds.formUnion(claim.media) }
            guard let name = claim.name else { continue }
            if claim.kind == .person { query.people.append(name.ids) } else { query.places.append(name.ids) }
        }
        let rest = meaning(text, words, claims)
        query.terms = rest.words.map { SearchWords.patterns(words[$0].folded) }
        // The name of a month alone shows nothing that could be seen in a picture.
        let isOnlyTime = rest.words.allSatisfy { from[$0] == SearchPart.Kind.time.rawValue + 1 && !SearchWords.knows(words[$0].folded) }
        query.meaning = isOnlyTime || from.values.contains(Self.onlyWritten) ? "" : rest.text
        return query.isEmpty ? nil : query
    }

    private func parts(_ text: String, _ words: [Word], _ claims: [Claim]) -> [SearchPart] {
        var parts: [SearchPart] = []
        func add(_ kind: SearchPart.Kind, _ label: String, _ claims: [Claim]) { parts.append(SearchPart(kind: kind, label: label, rest: without(claims.map(\.words), text, words))) }
        let dated = claims.filter { claim in if let time = claim.time, case .weekdays = time { false } else { claim.time != nil } }
        for claim in claims {
            if case .weekdays(let days) = claim.time { add(.time, time.label(weekdays: days), [claim]) } else if claim.time != nil {
                // A month and its year are one thing.
                if claim.words == dated.first?.words, let label = time.resolve(dated.compactMap(\.time), years: years)?.label { add(.time, label, dated) }
            } else if !claim.media.isEmpty { add(.media, claim.media.map(\.label).sorted().formatted(.list(type: .or).locale(locale)), [claim]) } else if let name = claim.name { add(claim.kind, name.label, [claim]) }
        }
        return parts
    }

    /// What stays in the field. The small word before what was taken away goes with it.
    private func without(_ ranges: [Range<Int>], _ text: String, _ words: [Word]) -> String {
        var gone = IndexSet()
        for range in ranges {
            gone.insert(integersIn: range)
            var index = range.lowerBound - 1
            while index >= 0, SearchWords.filler.contains(words[index].folded) { gone.insert(index); index -= 1 }
        }
        var left = words.indices.filter { !gone.contains($0) }
        while let first = left.first, SearchWords.filler.contains(words[first].folded) { left.removeFirst() }
        return left.map { String(words[$0].text) }.joined(separator: " ")
    }
}
