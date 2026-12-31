import PhotoClient
import SwiftUI

/// Faces that could be a person as well, the most similar first.
nonisolated struct FaceCandidates {
    struct Candidate: Identifiable, Sendable {
        let cover: FaceCover
        let similarity: Float
        var id: String { cover.id }
    }

    static let range: ClosedRange<Double> = 0.25...0.65
    static let usual: Float = 0.42

    static func find(_ person: String, in table: FaceTable) async -> [Candidate] {
        let locked = await LockedAlbums.shared.photos
        let found = await compare(person, table)
        guard !locked.isEmpty else { return found }
        return await MainActor.run { found.filter { !FacePeople.shared.isLocked($0.cover.file) } }
    }

    @concurrent
    private static func compare(_ person: String, _ table: FaceTable) async -> [Candidate] {
        let faces = table.faces
        let mine = faces.indices.filter { faces[$0].personId == person }
        let photos = Set(mine.map { faces[$0].fileId })
        let known = Array(mine.filter { !faces[$0].isBad }.sorted { faces[$0].score > faces[$1].score }.prefix(24))
        guard !known.isEmpty else { return [] }
        // Whoever has a name or was hidden is somebody else.
        let others = Set(table.people.filter { $0.name != nil || $0.isIgnored }.map(\.id))
        let turnedDown = Set(table.people.filter { $0.rejectedPersonIds.contains(person) }.map(\.id))
        let open = faces.indices.filter { index in
            let face = faces[index]
            guard face.personId != person, !photos.contains(face.fileId), !face.isBad, !face.rejectedPersonIds.contains(person) else { return false }
            return face.personId.map { !others.contains($0) && !turnedDown.contains($0) } ?? true
        }
        guard !open.isEmpty else { return [] }
        let product = table.numbers.picked(open).similarities(to: table.numbers.picked(known))
        let count = min(3, known.count)
        return open.enumerated().map { row, index in
            let closest = product[row * known.count..<(row + 1) * known.count].sorted(by: >).prefix(count)
            return Candidate(cover: FaceCover(faces[index]), similarity: closest.reduce(0, +) / Float(count))
        }
        .filter { Double($0.similarity) >= range.lowerBound }
        .sorted { ($0.similarity, $1.id) > ($1.similarity, $0.id) }
    }
}

/// Likely faces from the last look, so that they are there at once when the page of the person opens again. Only in memory.
final class LikelyFaces {
    static let shared = LikelyFaces()

    private var revision = -1
    private var found: [String: [FaceCover]] = [:]
    private var searching: Set<String> = []

    func look(for person: String) {
        let current = FacePeople.shared.revision
        if revision != current { (revision, found) = (current, [:]) }
        guard found[person] == nil, let session = Account.shared.session, searching.insert(person).inserted else { return }
        Task {
            defer { searching.remove(person) }
            guard let table = try? await FaceTable.load(session) else { return }
            let faces = await FaceCandidates.find(person, in: table).filter { $0.similarity >= FaceCandidates.usual }.map(\.cover)
            if revision == current, FacePeople.shared.revision == current { found[person] = faces }
        }
    }

    /// Nobody when it takes longer.
    func faces(of person: String, until end: ContinuousClock.Instant) async -> [FaceCover] {
        while found[person] == nil, searching.contains(person), .now < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        return revision == FacePeople.shared.revision ? (found[person] ?? []).filter { !FacePeople.shared.isLocked($0.file) } : []
    }
}

/// All of them at once instead of one question after the other. How similar they have to be can be changed.
struct FaceMorePage: View {
    let person: FacePerson
    var saved: () -> Void = {}
    @State private var found: [FaceCandidates.Candidate]?
    @State private var limit = Double(FaceCandidates.usual)
    @State private var leftOut: Set<FaceCover> = []
    @State private var opened: FaceCover?
    @State private var isBusy = false
    @State private var problem: String?
    @State private var failure: String?
    private var name: String { person.name ?? String(localized: "diese Person") }
    private var shown: [FaceCover] { (found ?? []).prefix { Double($0.similarity) >= limit }.map(\.cover) }

    var body: some View {
        let shown = shown
        let count = Set(shown.filter { !leftOut.contains($0) }.map(\.file)).count
        VStack(spacing: 0) {
            PanelPage(title: "Ist das auch \(name)?") {
                VStack(alignment: .leading, spacing: 12) {
                    ReceiptBar().padding(.horizontal, -16)
                    if let failure { LoadFailed(text: failure) { Task { await load() } } } else if let found {
                        if found.isEmpty {
                            EmptyMessage(icon: "checkmark.circle", title: "Nichts mehr gefunden", message: "Kein anderes Gesicht sieht \(name) ähnlich.").padding(.top, 40)
                        } else {
                            strictness
                            Hint(shown.isEmpty ? "So ähnlich ist kein Gesicht. Schiebe den Regler nach rechts." : "Tippe auf ein Bild, das nicht \(name) ist.")
                            FaceGrid(faces: shown) { face in
                                FaceTile(cover: face, isLeftOut: leftOut.contains(face)) { if leftOut.remove(face) == nil { leftOut.insert(face) } }.showsPhoto(of: face) { opened = $0 }
                            }
                        }
                    } else { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
                }
                .padding(.horizontal, 16)
            }
            if !shown.isEmpty {
                Line()
                if let problem { FormError(text: problem).padding(.horizontal, 16).padding(.top, 10).frame(maxWidth: 640, alignment: .leading) }
                Button { save(shown) } label: { Text(count == 0 ? "Nicht \(name)" : "\(count) Fotos hinzufügen").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: 640)
                    .accessibilityIdentifier("faces-add")
            }
        }
        .disabled(isBusy)
        .task { await load() }
        .modifier(OpensFacePhoto(cover: $opened))
    }

    /// To the right, less similar faces appear as well.
    private var strictness: some View {
        let range = FaceCandidates.range
        return VStack(spacing: 0) {
            Slider(value: Binding { range.upperBound + range.lowerBound - limit } set: { limit = range.upperBound + range.lowerBound - $0 }, in: range)
                .tint(Theme.ink)
                .frame(minHeight: 44)
                .accessibilityLabel("Auswahl")
                .accessibilityValue(Text("\(shown.count) Gesichter"))
                .accessibilityIdentifier("faces-limit")
            HStack {
                Text("Nur sehr ähnliche")
                Spacer()
                Text("Auch weniger ähnliche")
            }
            .font(.brand(14, relativeTo: .footnote))
            .foregroundStyle(Theme.muted)
            .accessibilityHidden(true)
        }
    }

    private func load() async {
        failure = nil
        do { found = await FaceCandidates.find(person.id, in: try await FaceTable.load(try Account.shared.signedIn())) } catch {
            if !Task.isCancelled { (found, failure) = (nil, ErrorText.text(error)) }
        }
    }

    private func save(_ shown: [FaceCover]) {
        // Two faces of one photo cannot both be this person, the more similar one is.
        var files: Set<String> = []
        let edits = shown.compactMap { face -> FaceEdit? in
            if leftOut.contains(face) { return FaceEdit(face: face.ref, change: .reject(personId: person.id)) }
            return files.insert(face.file).inserted ? FaceEdit(face: face.ref, change: .assign(personId: person.id)) : nil
        }
        let text = files.isEmpty ? String(localized: "Nicht \(name)") : String(localized: "\(files.count) Fotos zu \(name) hinzugefügt")
        (isBusy, problem) = (true, nil)
        Task {
            defer { isBusy = false }
            do {
                try await FacePeople.shared.change(text) { try await $0.changeFaces(edits: edits) }
                leftOut = []
                saved()
                await load()
            } catch { problem = ErrorText.text(error) }
        }
    }
}
