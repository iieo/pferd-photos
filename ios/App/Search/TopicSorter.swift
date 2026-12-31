import Foundation

/// Which photos belong to a `SearchTopic`. Works with what the look through all photos found out, only on this device, and looks at every photo once.
actor TopicSorter {
    static let shared = TopicSorter()

    /// Only of photos for which something speaks.
    private var points: [String: TopicRules.Points] = [:]
    private var keys: [String: UInt32] = [:]
    private var meanings: [UInt32: TopicRules.Points] = [:]
    private var missing: Set<UInt32> = []
    private var found: [SearchTopic: Set<String>] = [:]
    private var running: Task<Void, Never>?

    /// `PhotoItem.id`, also of locked photos.
    func photos(of topic: SearchTopic) async -> Set<String> {
        await finish()
        let task = Task { await sort() }
        running = task
        await task.value
        return found[topic] ?? []
    }

    /// When the notes are deleted.
    func forget() async {
        await finish()
        (points, keys, meanings, missing, found) = ([:], [:], [:], [], [:])
    }

    private func finish() async { while let running { await running.value } }

    private func sort() async {
        defer { running = nil }
        let changed = await NoteBook.shared.takeUnsorted()
        guard !changed.isEmpty || !missing.isEmpty else { return }
        for (id, note) in changed {
            points[id] = note.map(TopicRules.points).flatMap { $0.isEmpty ? nil : $0 }
            keys[id] = note?.meaning
        }
        let used = Set(keys.values)
        meanings = meanings.filter { used.contains($0.key) }
        missing = missing.intersection(used).union(changed.values.compactMap { $0?.meaning }.filter { meanings[$0] == nil })
        if !missing.isEmpty, let prompts = await TopicMeaning.shared.prompts() {
            let rows = await NoteBook.shared.meanings(of: missing)
            for key in missing { meanings[key] = [:] }
            missing = []
            // A video has some rows, but videos are left out here anyway.
            rows.compare(with: prompts) { meanings[$0] = TopicMeaning.points($1) }
        }
        found = [:]
        for id in Set(points.keys).union(keys.keys) {
            for topic in TopicRules.topics(points[id] ?? [:], keys[id].flatMap { meanings[$0] } ?? [:]) { found[topic, default: []].insert(id) }
        }
    }
}

/// What the topics look like, in words for the model that compares text with pictures.
actor TopicMeaning {
    static let shared = TopicMeaning()

    private var numbers: [[Float]]?

    /// `nil` in a build without the model.
    func prompts() async -> [[Float]]? {
        if let numbers { return numbers }
        guard Meaning.isAvailable else { return nil }
        var all: [[Float]] = []
        for (_, text) in Self.texts {
            guard let numbers = try? await TextMeaning.shared.numbers(for: text) else { return nil }
            all.append(numbers)
        }
        numbers = all
        return all
    }

    /// Measured with 968 pictures, see README.md.
    private static let near: Float = 0.105
    private static let sure: Float = 0.125
    /// How much closer it has to be than everything that is no topic.
    private static let lead: Float = 0.03
    /// What is almost as close as the closest topic counts as well, a receipt is also a document.
    private static let share: Float = 0.015

    static func points(_ scores: some Collection<Float>) -> TopicRules.Points {
        var best: [SearchTopic: Float] = [:], other: Float = -1
        for ((topic, _), score) in zip(texts, scores) { if let topic { best[topic] = max(best[topic] ?? -1, score) } else { other = max(other, score) } }
        guard let first = best.values.max() else { return [:] }
        return best.filter { $0.value >= max(near, other, first - share) }.mapValues { $0 >= max(sure, other + lead) ? 2 : 1 }
    }

    /// Without a topic: what else there is with words on it, and what most pictures show.
    static let texts: [(topic: SearchTopic?, text: String)] = [
        (.documents, "a photo of a printed document"),
        (.documents, "a scanned letter on white paper"),
        (.documents, "an official form with text fields"),
        (.documents, "a certificate or diploma"),
        (.documents, "a contract with signature"),
        (.receipts, "a photo of a store receipt"),
        (.receipts, "a kassenzettel"),
        (.receipts, "an invoice with prices and total"),
        (.cards, "a photo of an identity card"),
        (.cards, "a driving licence card"),
        (.cards, "a passport page with photo"),
        (.cards, "a credit card"),
        (.cards, "a health insurance card"),
        (.tickets, "a photo of an admission ticket"),
        (.tickets, "a boarding pass"),
        (.tickets, "a train ticket"),
        (.tickets, "a concert ticket stub"),
        (.notes, "handwritten notes on paper"),
        (.notes, "a whiteboard with writing"),
        (.notes, "a blackboard with chalk writing"),
        (.notes, "sticky notes"),
        (.notes, "a flipchart with handwriting"),
        (.notes, "a handwritten shopping list"),
        (.codes, "a qr code"),
        (.codes, "a photo of a qr code on paper"),
        (.contacts, "a photo of a business card"),
        (.contacts, "a visitenkarte with name and phone number"),
        (.medicine, "a box of medicine"),
        (.medicine, "a blister pack of pills"),
        (.medicine, "a prescription drug bottle"),
        (nil, "a landscape with sky and mountains"),
        (nil, "a photo of people"),
        (nil, "a portrait of a person"),
        (nil, "a photo of an animal"),
        (nil, "a plate of food"),
        (nil, "a building in a city"),
        (nil, "a street sign"),
        (nil, "a shop front with a sign"),
        (nil, "a poster on a wall"),
        (nil, "an advertisement"),
        (nil, "an information board outdoors"),
        (nil, "a book cover"),
        (nil, "an open book page"),
        (nil, "a newspaper page"),
        (nil, "a restaurant menu"),
        (nil, "a painting"),
        (nil, "a stone monument with inscription"),
        (nil, "a map"),
        (nil, "a computer screen"),
        (nil, "a screenshot of an app"),
        (nil, "a chat conversation screenshot"),
        (nil, "a food package in a supermarket"),
        (nil, "a car with a license plate"),
        (nil, "the interior of a room"),
        (nil, "a drawing"),
        (nil, "an electronic device"),
        (nil, "a playing card"),
        (nil, "a postage stamp"),
        (nil, "a logo"),
        (nil, "flowers and plants"),
    ]
}
