import Foundation

/// Splits text into the numbers the text model was trained with. Has to answer exactly like the original, see `MeaningTests`.
nonisolated struct MeaningTokens: Sendable {
    static let length = 64
    private static let end: Int32 = 1
    /// The list starts with four marks and all bytes, they never come from text directly.
    private static let firstByte: Int32 = 4
    private static let firstPiece = 260

    /// Pieces of words with their place in the list. The one further up is joined first.
    private let places: [String: Int32]

    init(_ file: URL) throws { self.init(try String(contentsOf: file, encoding: .utf8)) }

    init(_ list: String) {
        var places: [String: Int32] = [:]
        for (place, piece) in list.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where place >= Self.firstPiece && !piece.isEmpty { places[String(piece)] = Int32(place) }
        self.places = places
    }

    /// Filled up with zeros.
    func numbers(for text: String) -> [Int32] {
        var numbers: [Int32] = []
        for (index, word) in text.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).enumerated() {
            guard numbers.count < Self.length - 1 else { break }
            // Nobody types longer words, and the time grows with the square.
            numbers += self.numbers(word: (index == 0 ? "" : "▁") + word.prefix(100))
        }
        numbers = numbers.prefix(Self.length - 1) + [Self.end]
        return numbers + Array(repeating: 0, count: Self.length - numbers.count)
    }

    private func numbers(word: String) -> [Int32] {
        var parts: [(text: String, place: Int32)] = word.unicodeScalars.flatMap { scalar in
            let text = String(scalar)
            if let place = places[text] { return [(text, place)] }
            return text.utf8.map { ("", Self.firstByte + Int32($0)) }
        }
        while true {
            var best: (index: Int, text: String, place: Int32)?
            for index in parts.indices.dropLast() where !parts[index].text.isEmpty && !parts[index + 1].text.isEmpty {
                let text = parts[index].text + parts[index + 1].text
                if let place = places[text], place < best?.place ?? .max { best = (index, text, place) }
            }
            guard let best else { return parts.map(\.place) }
            parts.replaceSubrange(best.index...best.index + 1, with: [(best.text, best.place)])
        }
    }
}
