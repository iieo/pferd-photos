import CoreLocation
import Foundation

/// One line of the information: what it is, what it says, and how that is spoken when the short form is hard to listen to.
nonisolated struct Fact: Sendable, Equatable, Identifiable {
    let label: String
    let value: String
    var spoken: String?
    var id: String { label }
}

nonisolated struct FactGroup: Sendable, Equatable, Identifiable {
    let title: String
    let facts: [Fact]
    var id: String { title }
}

/// Where the photo is kept and how it got there.
nonisolated struct KeptFacts: Sendable, Equatable {
    /// Live Photo, burst and the like.
    var kinds: [String] = []
    /// Only a smaller version is here. `nil` as long as nobody knows, or when it is not on this device at all.
    var isInCloud: Bool?
    var isOnDevice = false
    var server: String?
    var saved: Date?
    var origin: String?
    var sharedBy: String?
    var changed: Date?
}

nonisolated struct FactText: Sendable {
    var locale = Locale.current

    private func number(_ value: Double, _ digits: ClosedRange<Int> = 0...1) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(locale))
    }

    // MARK: Camera

    /// "iPhone 15 Pro" says enough, most others need their maker.
    static func camera(make: String?, model: String?) -> String? {
        guard let model else { return make }
        guard let make, make.lowercased() != "apple", let maker = make.split(separator: " ").first, !model.lowercased().hasPrefix(maker.lowercased()) else { return model }
        return "\(maker.count > 3 && maker == maker.uppercased() ? maker.capitalized : String(maker)) \(model)"
    }

    /// The name of the camera is already there.
    static func lens(_ lens: String?, model: String?) -> String? {
        guard let lens, let model, lens.lowercased().hasPrefix(model.lowercased()) else { return lens }
        let rest = lens.dropFirst(model.count).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    func aperture(_ value: Double) -> String { "ƒ\u{2009}\(number(value))" }

    func exposure(_ seconds: Double) -> String { seconds < 0.3 ? "1/\(Int((1 / seconds).rounded()))\u{00A0}s" : "\(number(seconds))\u{00A0}s" }

    func focal(_ value: Double) -> String { "\(number(value))\u{00A0}mm" }

    func bias(_ value: Double) -> String { "\(value.formatted(.number.precision(.fractionLength(0...1)).sign(strategy: .always(includingZero: false)).locale(locale)))\u{00A0}EV" }

    /// The four numbers photographers look for, side by side.
    func shot(_ file: FileFacts) -> (shown: String, spoken: String)? {
        var shown: [String] = [], spoken: [String] = []
        if let focal = file.focal35 ?? file.focal {
            shown.append(self.focal(focal))
            spoken.append(String(localized: "Brennweite \(number(focal)) Millimeter"))
        }
        if let aperture = file.aperture {
            shown.append(self.aperture(aperture))
            spoken.append(String(localized: "Blende f \(number(aperture))"))
        }
        if let exposure = file.exposure {
            shown.append(self.exposure(exposure))
            spoken.append(String(localized: "Belichtungszeit \(self.spoken(exposure))"))
        }
        if let iso = file.iso {
            shown.append("ISO\u{00A0}\(Int(iso))")
            spoken.append("ISO \(Int(iso))")
        }
        return shown.isEmpty ? nil : (shown.joined(separator: "   "), spoken.joined(separator: ", "))
    }

    private func spoken(_ seconds: Double) -> String { seconds < 0.3 ? String(localized: "1/\(Int((1 / seconds).rounded())) Sekunde") : String(localized: "\(number(seconds)) Sekunden") }

    // MARK: File

    func megapixels(_ width: Int, _ height: Int) -> String? {
        let value = Double(max(0, width)) * Double(max(0, height)) / 1_000_000
        guard value >= 0.1 else { return nil }
        return "\(number(value, value < 10 ? 0...1 : 0...0))\u{00A0}MP"
    }

    /// The usual names where the photo is close enough to one, with the longer side where it is.
    func ratio(_ width: Int, _ height: Int) -> String? {
        guard width > 0, height > 0 else { return nil }
        let ratio = Double(max(width, height)) / Double(min(width, height))
        guard ratio < 1000 else { return nil }
        let usual: [(Double, Double)] = [(1, 1), (5, 4), (4, 3), (3, 2), (16, 10), (16, 9), (2, 1), (19.5, 9), (21, 9)]
        let found = usual.first { abs($0.0 / $0.1 / ratio - 1) < 0.008 } ?? (ratio, 1)
        let sides = [number(found.0, 0...(found.1 == 1 ? 2 : 1)), number(found.1)]
        return (width >= height ? sides : sides.reversed()).joined(separator: ":")
    }

    func bytes(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file).locale(locale)) }

    func bitRate(_ bits: Double) -> String { bits >= 1_000_000 ? "\(number(bits / 1_000_000)) Mbit/s" : "\(number(bits / 1000, 0...0)) kbit/s" }

    static func zone(_ minutes: Int) -> String {
        let (hours, rest) = abs(minutes).quotientAndRemainder(dividingBy: 60)
        return minutes == 0 ? "UTC" : "UTC\(minutes < 0 ? "−" : "+")\(hours)\(rest == 0 ? "" : ":\(rest < 10 ? "0" : "")\(rest)")"
    }

    func moment(_ date: Date) -> String { date.formatted(Date.FormatStyle(date: .long, time: .shortened, locale: locale)) }

    // MARK: Place

    func coordinates(_ place: CLLocationCoordinate2D) -> String {
        "\(place.latitude.formatted(.number.precision(.fractionLength(4)).locale(locale))), \(place.longitude.formatted(.number.precision(.fractionLength(4)).locale(locale)))"
    }

    func height(_ meters: Double) -> String? { meters.isFinite && (-12000...100_000).contains(meters) ? "\(number(meters, 0...0))\u{00A0}m" : nil }

    static func direction(_ degrees: Double) -> String {
        let names = [
            String(localized: "Nord"), String(localized: "Nordost"), String(localized: "Ost"), String(localized: "Südost"),
            String(localized: "Süd"), String(localized: "Südwest"), String(localized: "West"), String(localized: "Nordwest"),
        ]
        return names[Int((degrees / 45).rounded()) % 8]
    }

    // MARK: Everything

    /// Only what is known. What already stands above is repeated where it completes the picture.
    func groups(_ file: FileFacts, _ kept: KeptFacts, isVideo: Bool) -> [FactGroup] {
        func group(_ title: String, _ facts: [Fact?]) -> FactGroup? {
            let facts = facts.compactMap { $0 }
            return facts.isEmpty ? nil : FactGroup(title: title, facts: facts)
        }
        func fact(_ label: String, _ value: String?, spoken: String? = nil) -> Fact? { value.map { Fact(label: label, value: $0, spoken: spoken) } }

        let device = !kept.isOnDevice ? nil : kept.isInCloud == true ? String(localized: "Kleinere Fassung") : kept.isInCloud == false ? String(localized: "In voller Größe") : String(localized: "Ja")
        let color = [file.profile, file.depth.map { "\($0) Bit" }].compactMap { $0 }.joined(separator: ", ")
        let length = file.seconds.map { Duration.seconds($0) }
        return [
            group(String(localized: "Speicherort"), [
                fact(String(localized: "Dieses Gerät"), device),
                fact("iCloud", kept.isInCloud == true ? String(localized: "In voller Größe") : nil),
                fact(String(localized: "Sicherung"), kept.server),
                fact(String(localized: "Gesichert am"), kept.saved.map(moment)),
                fact(String(localized: "Herkunft"), kept.origin),
                fact(String(localized: "Geteilt von"), kept.sharedBy),
            ]),
            group(String(localized: "Aufnahme"), [
                fact(String(localized: "Hersteller"), file.make),
                fact(String(localized: "Modell"), file.model),
                fact(String(localized: "Objektiv"), Self.lens(file.lens, model: file.model)),
                fact(String(localized: "Brennweite"), file.focal.map(focal), spoken: file.focal.map { String(localized: "\(number($0)) Millimeter") }),
                fact(String(localized: "Wie bei Kleinbild"), file.focal35.map(focal), spoken: file.focal35.map { String(localized: "\(number($0)) Millimeter") }),
                fact(String(localized: "Blende"), file.aperture.map(aperture), spoken: file.aperture.map { "f \(number($0))" }),
                fact(String(localized: "Belichtungszeit"), file.exposure.map(exposure), spoken: file.exposure.map(spoken)),
                fact("ISO", file.iso.map { "\(Int($0))" }),
                fact(String(localized: "Belichtungskorrektur"), file.bias.map(bias)),
                fact(String(localized: "Blitz"), file.hasFlashed.map { $0 ? String(localized: "Ausgelöst") : String(localized: "Nicht ausgelöst") }),
                fact(String(localized: "Blickrichtung"), file.direction.map { "\(Self.direction($0)), \(number($0, 0...0))°" }),
                fact(String(localized: "Zeitzone"), file.offsetMinutes.map(Self.zone)),
            ]),
            group(isVideo ? String(localized: "Video") : String(localized: "Datei"), [
                fact(String(localized: "Art"), kept.kinds.isEmpty ? nil : kept.kinds.joined(separator: ", ")),
                fact(String(localized: "Dateiformat"), file.format),
                fact(String(localized: "Größe"), file.bytes.map(bytes)),
                fact(String(localized: "Abmessungen"), file.width > 0 && file.height > 0 ? "\(file.width) × \(file.height)" : nil),
                fact(String(localized: "Seitenverhältnis"), ratio(file.width, file.height)),
                fact(String(localized: "Farbe"), color.isEmpty ? nil : color),
                fact("HDR", file.isHDR ? String(localized: "Ja") : nil),
                fact(String(localized: "Dauer"), length?.formatted(.time(pattern: file.seconds ?? 0 >= 3600 ? .hourMinuteSecond : .minuteSecond)), spoken: length?.formatted(.units(width: .wide).locale(locale))),
                fact("Codec", file.codec),
                fact(String(localized: "Bildrate"), file.frameRate.map { String(localized: "\(number($0)) Bilder/s") }, spoken: file.frameRate.map { String(localized: "\(number($0)) Bilder pro Sekunde") }),
                fact(String(localized: "Bitrate"), file.bitRate.map(bitRate)),
                fact(String(localized: "Ton"), file.sound ?? (isVideo && file.codec != nil ? String(localized: "Ohne Ton") : nil)),
                fact("Software", file.software),
                fact(String(localized: "Geändert am"), kept.changed.map(moment)),
            ]),
            group(String(localized: "Rechte"), [
                fact(String(localized: "Autor"), file.author),
                fact("Copyright", file.copyright),
            ]),
        ].compactMap { $0 }
    }
}

/// Where a photo was taken, in words. Nobody is asked for it.
nonisolated struct PlaceFacts: Sendable, Equatable {
    var latitude: Double
    var longitude: Double
    var meters: Double?
    var name: String?

    init?(latitude: Double, longitude: Double, meters: Double?, name: String? = nil) {
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        (self.latitude, self.longitude, self.meters, self.name) = (latitude, longitude, meters, Clean.text(name))
    }

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }

    /// Large cities reach about this far from their middle.
    private static let within = 15_000.0

    @concurrent
    func named(isGerman: Bool, home: String? = Locale.current.region?.identifier) async -> PlaceFacts {
        guard let town = Places.shared.nearest(latitude: latitude, longitude: longitude) else { return self }
        let middle = CLLocation(latitude: town.latitude, longitude: town.longitude)
        let isNear = middle.distance(from: CLLocation(latitude: latitude, longitude: longitude)) <= Self.within
        let name = town.town(isGerman: isGerman)
        // At home the region says more than the country.
        let wider = town.country == home && !town.region.isEmpty ? town.region : town.country(isGerman: isGerman)
        let whole = [name, wider == name ? nil : wider].compactMap { $0 }.joined(separator: ", ")
        var result = self
        result.name = isNear ? whole : String(localized: "Nahe \(whole)")
        return result
    }
}
