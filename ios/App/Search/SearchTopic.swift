import Foundation

/// Things people take a picture of to have them at hand later.
nonisolated enum SearchTopic: String, CaseIterable, Sendable {
    case documents, receipts, cards, tickets, notes, codes, contacts, wifi, medicine

    /// How many photos each had when they were last counted on this device.
    static var lastCounts: [SearchTopic: Int]? {
        get {
            (UserDefaults.standard.dictionary(forKey: "topicCounts") as? [String: Int]).map { saved in
                Dictionary(uniqueKeysWithValues: saved.compactMap { name, count in SearchTopic(rawValue: name).map { ($0, count) } })
            }
        }
        set { UserDefaults.standard.set(newValue.map { counts in Dictionary(uniqueKeysWithValues: counts.map { ($0.key.rawValue, $0.value) }) }, forKey: "topicCounts") }
    }

    var label: String {
        switch self {
        case .documents: String(localized: "Dokumente")
        case .receipts: String(localized: "Belege")
        case .cards: String(localized: "Ausweise und Karten")
        case .tickets: String(localized: "Tickets und Buchungen")
        case .notes: String(localized: "Notizen und Tafeln")
        case .codes: String(localized: "QR-Codes")
        case .contacts: String(localized: "Visitenkarten")
        case .wifi: String(localized: "WLAN-Zugänge")
        case .medicine: String(localized: "Medikamente")
        }
    }

    var icon: String {
        switch self {
        case .documents: "doc.text"
        case .receipts: "scroll"
        case .cards: "person.text.rectangle"
        case .tickets: "ticket"
        case .notes: "note.text"
        case .codes: "qrcode"
        case .contacts: "person.crop.rectangle"
        case .wifi: "wifi"
        case .medicine: "pills"
        }
    }
}

/// Decides what a photo is from its motifs, its text and its meaning. No single hint is enough unless it is sure, rather something is missed than that a landscape is among the cards.
nonisolated enum TopicRules {
    typealias Points = [SearchTopic: Int]

    /// From here on a photo belongs to a topic. A hint counts 1, something sure 2.
    static let enough = 2

    static func topics(_ note: Points, _ meaning: Points) -> Set<SearchTopic> {
        Set(SearchTopic.allCases.filter { note[$0, default: 0] + meaning[$0, default: 0] >= enough })
    }

    static func points(_ note: PhotoNote) -> Points {
        var points: Points = [:]
        for topic in Set(note.motifs.compactMap { motifs[$0] }) { points[topic, default: 0] += 1 }
        if let text = note.text, !text.isEmpty { points.merge(written(text), uniquingKeysWith: +) }
        // One that cannot be read is mostly just a pattern.
        if let hasCode = note.hasCode { points[.codes] = hasCode ? enough : -1 }
        return points
    }

    private static let motifs: [String: SearchTopic] = [
        "document": .documents, "receipt": .receipts, "passport": .cards, "credit_card": .cards, "ticket": .tickets,
        "handwriting": .notes, "whiteboard": .notes, "chalkboard": .notes, "flipchart": .notes, "sticky_note": .notes, "medicine": .medicine,
    ]

    // MARK: Text

    /// What the words, folded by `SearchWords`, say about a topic. Each counts once.
    private struct Words {
        /// From how much on it is a hint, and from how much on sure.
        let hint: Int
        let sure: Int
        /// More words than that are a page about it.
        var most = Int.max
        let weights: [Int: [String]]
    }

    private static let words: [SearchTopic: Words] = [
        .documents: Words(hint: 3, sure: 6, weights: [
            1: ["betreff", "anlage", "anlagen", "hiermit", "antrag", "vertrag", "unterschrift", "kundennummer", "versicherung", "sachbearbeiter", "contract", "agreement", "signature", "regards", "hereby", "undersigned", "seite", "page", "datum", "ref"],
            2: ["zeugnis", "formular", "kundigung", "finanzamt", "certificate", "certify", "diploma", "sincerely", "dear sir", "dear madam", "to whom", "landratsamt", "versicherungsnummer", "steuernummer", "vertragsnummer", "freundlichen grussen"],
            3: ["sehr geehrte", "sehr geehrter", "aktenzeichen", "geschaftszeichen", "bescheid", "bescheinigung", "urkunde", "geburtsurkunde", "vollmacht", "mietvertrag", "arbeitsvertrag", "kaufvertrag", "steuerbescheid", "versicherungsschein", "hereby certify"],
        ]),
        .receipts: Words(hint: 4, sure: 6, weights: [
            1: ["summe", "total", "rechnung", "invoice", "bon", "kasse", "netto", "brutto", "eur", "vat", "tax", "ust", "bar", "cash", "change", "betrag", "gegeben", "filiale", "visa", "mastercard", "qty", "menge", "balance", "terminal"],
            2: ["mwst", "zwischensumme", "subtotal", "sub total", "gesamtbetrag", "gesamtsumme", "ruckgeld", "wechselgeld", "girocard", "kartenzahlung", "quittung", "receipt", "rechnungsnummer", "rechnungsbetrag", "invoice number", "amount due", "zu zahlen", "sales tax"],
            3: ["kassenbon", "kassenbeleg", "kundenbeleg", "handlerbeleg"],
        ]),
        .cards: Words(hint: 2, sure: 5, most: 90, weights: [
            1: ["versicherung", "unterschrift", "signature", "geburtsdatum", "geburtstag", "geburtsort", "nationality", "debit", "visa", "mastercard", "girocard", "gultig bis", "valid until", "expiry", "surname", "given names", "vornamen", "mitgliedsnummer", "sex", "height", "bundesrepublik deutschland"],
            2: ["fuhrerschein", "staatsangehorigkeit", "date of birth", "place of birth", "valid thru", "good thru", "date of expiry", "mitgliedsausweis", "mitgliedskarte", "ausweisnummer", "driver license", "drivers license", "driver s license", "reisepass", "passport", "studierendenausweis", "schulerausweis", "student id", "member since", "schwerbehindertenausweis"],
            3: ["personalausweis", "identity card", "driving licence", "gesundheitskarte", "krankenversichertenkarte", "health insurance card"],
        ]),
        .tickets: Words(hint: 3, sure: 6, most: 300, weights: [
            1: ["gate", "seat", "sitz", "reihe", "row", "abflug", "departure", "departs", "arrival", "ankunft", "flight", "flug", "ticket", "wagen", "gleis", "platform", "passenger", "fahrgast", "block", "reservierung", "reservation", "einlass", "beginn", "section", "admission", "doors", "check in", "class", "klasse", "reisende", "gultig"],
            2: ["boarding", "sitzplatz", "buchungsnummer", "buchungscode", "auftragsnummer", "pnr", "sparpreis", "flexpreis", "hinfahrt", "general admission", "einzelfahrt", "tageskarte", "parkschein", "boarding time", "booking number", "confirmation number"],
            3: ["boarding pass", "bordkarte", "booking reference", "admit one", "eintrittskarte", "fahrkarte", "fahrschein", "onlineticket", "online ticket", "handyticket", "buchungsbestatigung", "reservierungsbestatigung", "booking confirmation"],
        ]),
        .notes: Words(hint: 1, sure: 9, most: 80, weights: [1: ["einkaufsliste", "einkaufszettel", "to do", "todo", "notizen", "shopping list", "tagesordnung"]]),
        .contacts: Words(hint: 3, sure: 99, most: 60, weights: [
            1: ["tel", "telefon", "phone", "mobil", "mobile", "cell", "fax", "email", "e mail", "mail", "gmbh", "strasse", "str", "inc", "www", "geschaftsfuhrer", "manager", "director", "berater", "consultant"],
        ]),
        .medicine: Words(hint: 2, sure: 5, most: 250, weights: [
            1: ["mg", "ml", "tablets", "tabletten", "kapseln", "capsules", "wirkstoff", "arzt", "apotheke", "pharmacy", "rezept", "dosierung", "dosage", "dose", "rx", "sirup", "salbe"],
            2: ["ibuprofen", "paracetamol", "acetaminophen", "aspirin", "amoxicillin", "antibiotikum", "arzneimittel", "packungsbeilage", "prescription", "zum einnehmen", "refills", "active ingredient"],
            3: ["filmtabletten", "schmelztabletten", "hartkapseln", "apothekenpflichtig", "verschreibungspflichtig", "pzn", "film coated tablets", "coated tablets"],
        ]),
    ]

    private static let weights: [String: [(topic: SearchTopic, weight: Int)]] = words.reduce(into: [:]) { result, entry in
        for (weight, list) in entry.value.weights { for word in list { result[word, default: []].append((entry.key, weight)) } }
    }

    private static let networks: Set<String> = ["wlan", "wifi", "wi fi", "ssid", "netzwerkname", "wlan name", "network name"]
    private static let passwords: Set<String> = ["passwort", "password", "kennwort", "wlan schlussel", "netzwerkschlussel", "wpa", "wpa2", "wpa3", "wlan key", "wlan code", "wifi code", "security key"]

    /// Long enough for every pattern, and a page of a book does not take long.
    private static let mostLetters = 6000

    static func written(_ text: String) -> Points {
        let text = String(text.prefix(mostLetters))
        let single = SearchWords.fold(text).split(separator: " ").map(String.init)
        guard !single.isEmpty else { return [:] }
        var all = Set(single)
        for index in single.indices.dropFirst() {
            all.insert(single[index - 1] + " " + single[index])
            if index > 1 { all.insert(single[index - 2] + " " + single[index - 1] + " " + single[index]) }
        }
        var sums: Points = [:]
        for word in all { for (topic, weight) in weights[word, default: []] { sums[topic, default: 0] += weight } }

        // Patterns take longer than words, so they are only looked for where they can make a difference.
        func canBe(_ topic: SearchTopic, _ least: Int = 0) -> Bool { sums[topic, default: 0] >= least && single.count <= words[topic]?.most ?? 0 }
        if canBe(.receipts, 1) {
            let amounts = text.matches(of: amount).count
            sums[.receipts] = amounts > 0 ? sums[.receipts, default: 0] + min(amounts, 3) : min(sums[.receipts, default: 0], 3)
        }
        if canBe(.documents, 2), hasAccount(text) { sums[.documents, default: 0] += 1 }
        if canBe(.cards) {
            if text.contains("<"), text.contains(machineLine) { sums[.cards, default: 0] += 5 }
            if hasCardNumber(text) { sums[.cards, default: 0] += 2 }
        }
        if canBe(.contacts) {
            if text.contains("@"), text.contains(address) { sums[.contacts, default: 0] += 2 }
            if text.contains(phone) { sums[.contacts, default: 0] += 1 }
        }
        if single.count >= 80 { sums[.documents, default: 0] += 1 }

        var points: Points = [:]
        for (topic, sum) in sums {
            guard let words = words[topic], single.count <= words.most, sum >= words.hint else { continue }
            points[topic] = sum >= words.sure ? 2 : 1
        }
        // A chat about a password is long, a sign or the back of a router is not.
        if !all.isDisjoint(with: networks), !all.isDisjoint(with: passwords), single.count <= 60 { points[.wifi] = 2 }
        return points
    }

    nonisolated(unsafe) private static let amount = /\b\d{1,5}[.,]\d{2}\b(?![.,]?\d)/
    nonisolated(unsafe) private static let address = /[A-Za-z0-9._+-]+@[A-Za-z0-9-]+\.[A-Za-z.]{2,}/
    nonisolated(unsafe) private static let phone = /(?:\+|\b0)\d[\d \/().-]{6,}\d/
    nonisolated(unsafe) private static let account = /\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){3,7}(?: ?[A-Z0-9]{1,3})?\b/
    nonisolated(unsafe) private static let digits = /\b\d{4}[ -]?\d{4}[ -]?\d{4}[ -]?\d{4}\b/
    /// The lines for machines at the bottom of a passport or on the back of an identity card.
    nonisolated(unsafe) private static let machineLine = /[A-Z0-9]<{2,}[A-Z0-9<]|[A-Z0-9]{5,}<+[A-Z0-9<]{5,}/

    private static func hasAccount(_ text: String) -> Bool { text.matches(of: account).contains { isAccount(String($0.output)) } }

    /// The check digits of an IBAN are right.
    static func isAccount(_ text: String) -> Bool {
        let plain = text.filter { !$0.isWhitespace }
        guard (15...34).contains(plain.count) else { return false }
        var rest = 0
        for letter in plain.dropFirst(4) + plain.prefix(4) {
            guard let value = Int(String(letter), radix: 36) else { return false }
            rest = (rest * (value > 9 ? 100 : 10) + value) % 97
        }
        return rest == 1
    }

    private static func hasCardNumber(_ text: String) -> Bool {
        text.matches(of: digits).contains { match in
            let digits = match.output.compactMap(\.wholeNumberValue)
            let sum = digits.enumerated().reduce(0) { sum, digit in
                let value = digit.offset.isMultiple(of: 2) ? digit.element * 2 : digit.element
                return sum + (value > 9 ? value - 9 : value)
            }
            return digits[0] != 0 && sum.isMultiple(of: 10)
        }
    }
}
