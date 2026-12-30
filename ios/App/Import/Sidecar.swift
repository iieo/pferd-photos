import Foundation

/// The JSON file next to a photo. Google Takeout and the export of Ente Photos use the same fields.
nonisolated struct Sidecar: Sendable, Equatable {
    struct Place: Sendable, Equatable, Codable {
        let latitude: Double
        let longitude: Double
        var altitude: Double?
    }

    static let maximumBytes = 1 << 20

    var title: String?
    var caption: String?
    /// Seconds since 1970, always UTC.
    var taken: Int64?
    var place: Place?
    var isFavorite = false
    var isArchived = false
    var isTrashed = false
    /// Only in an export of Ente Photos: what kind of album a folder is.
    var kind: String?

    init() {}

    init?(_ data: Data) {
        guard data.count <= Self.maximumBytes, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // Older albums have everything one level deeper.
        let fields = json["albumData"] as? [String: Any] ?? json
        title = Self.text(fields["title"], maximum: 500)
        caption = Self.text(fields["description"], maximum: 4000)
        taken = Self.time(fields["photoTakenTime"])
        place = Self.place(fields["geoData"]) ?? Self.place(fields["geoDataExif"])
        isFavorite = fields["favorited"] as? Bool ?? false
        isArchived = fields["archived"] as? Bool ?? false
        isTrashed = fields["trashed"] as? Bool ?? false
        kind = ((fields["ente"] as? [String: Any])?["type"] as? String)?.lowercased()
    }

    private static func text(_ value: Any?, maximum: Int) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        // The client counts like this, and refuses what is longer.
        var short = String.UnicodeScalarView()
        short.append(contentsOf: text.unicodeScalars.prefix(maximum))
        return String(short)
    }

    private static func time(_ value: Any?) -> Int64? {
        let stamp = (value as? [String: Any])?["timestamp"]
        guard let seconds = (stamp as? String).flatMap(Int64.init) ?? (stamp as? NSNumber)?.int64Value else { return nil }
        // Zero stands for "unknown". The rest are the years 1800 to 2200.
        return seconds != 0 && (-5_364_662_400...7_258_118_400).contains(seconds) ? seconds : nil
    }

    private static func place(_ value: Any?) -> Place? {
        guard let fields = value as? [String: Any], let latitude = (fields["latitude"] as? NSNumber)?.doubleValue, let longitude = (fields["longitude"] as? NSNumber)?.doubleValue,
              abs(latitude) <= 90, abs(longitude) <= 180, latitude != 0 || longitude != 0 else { return nil }
        let altitude = (fields["altitude"] as? NSNumber)?.doubleValue
        return Place(latitude: latitude, longitude: longitude, altitude: altitude == 0 ? nil : altitude)
    }

    // MARK: Which file belongs to which photo

    /// Finds the JSON of a photo in the same folder. Google shortens long names and puts "(1)" elsewhere than in the photo's name.
    struct Matcher {
        private struct Name: Hashable {
            let base: String
            let number: String
        }

        private static let ending = ".supplemental-metadata"
        private static let edited = ["-edited", "-bearbeitet", "-modifié", "-editado", "-modificato", "-bewerkt", "-edytowane"]
        private var exact: [Name: Int] = [:]
        private var shortened: [Name: Int] = [:]
        private var stems: [Name: Int] = [:]

        /// Names without folder, all of them ending in ".json".
        init(_ files: [(name: String, index: Int)]) {
            for (file, index) in files {
                let name = Self.name(String(file.dropLast(5)))
                exact[name] = index
                // "IMG_1.jpg.supplemental-metadata" and every shorter form down to "IMG_1.jpg."
                if let dot = name.base.lastIndex(of: "."), Self.ending.hasPrefix(name.base[dot...]) {
                    exact[Name(base: String(name.base[..<dot]), number: name.number)] = index
                }
                if name.base.count >= 40 { shortened[name] = index }
                let photo = name.base.lastIndex(of: ".").map { Self.ending.hasPrefix(name.base[$0...]) ? String(name.base[..<$0]) : name.base } ?? name.base
                stems[Name(base: Self.split(photo).stem, number: name.number)] = index
            }
        }

        func index(for photo: String) -> Int? {
            let photo = photo.lowercased()
            if let found = exact[Name(base: photo, number: "")] { return found }
            let (stem, ending) = Matcher.split(photo)
            let numbered = Matcher.name(stem)
            var stems = [numbered.base]
            for suffix in Matcher.edited where numbered.base.hasSuffix(suffix) { stems.append(String(numbered.base.dropLast(suffix.count))) }
            for stem in stems {
                if let found = exact[Name(base: stem + ending, number: numbered.number)] { return found }
                let full = stem + ending + Matcher.ending
                for length in stride(from: min(full.count, 60), through: 40, by: -1) {
                    if let found = shortened[Name(base: String(full.prefix(length)), number: numbered.number)] { return found }
                }
            }
            // The moving half of a Live Photo has no file of its own.
            return ImportKind(name: photo) == .video ? self.stems[Name(base: numbered.base, number: numbered.number)] : nil
        }

        private static func name(_ text: String) -> Name {
            let text = text.lowercased()
            guard text.hasSuffix(")"), let open = text.lastIndex(of: "(") else { return Name(base: text, number: "") }
            let digits = text[text.index(after: open)..<text.index(before: text.endIndex)]
            guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy(\.isNumber) else { return Name(base: text, number: "") }
            return Name(base: String(text[..<open]), number: String(digits))
        }

        static func split(_ name: String) -> (stem: String, ending: String) {
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
            return (String(name[..<dot]), String(name[dot...]))
        }
    }
}
