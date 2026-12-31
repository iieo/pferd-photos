import Observation
import PhotoClient
import SwiftUI

/// One group after the other, with everything needed to go back.
@Observable
final class FaceNaming {
    struct Row: Identifiable, Equatable {
        let person: FacePerson
        let certainty: FaceTable.Certainty
        /// What the group was compared with.
        let face: FaceCover?
        var id: String { person.id }
    }

    private struct Step {
        let undo: FaceUndo
        let group: String
        let leftOut: Set<FaceRef>
    }

    private(set) var group: FacePerson?
    /// Only one group is asked about, then it ends with the person it now is.
    private(set) var isSingle = false
    private(set) var answered: FacePerson?
    private(set) var isOver = false
    private(set) var faces: [FaceCover] = []
    private(set) var rows: [Row] = []
    private(set) var isLoading = true
    private(set) var isBusy = false
    private(set) var problem: String?
    /// Why there is nothing to show, which does not mean that nobody is left.
    private(set) var failure: String?
    /// A picture that was wrong again and again.
    private(set) var suspect: Row?
    var leftOut: Set<FaceRef> = []
    var includesSingles = false

    @ObservationIgnored private var table: FaceTable?
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var failed: String?
    private var steps: [Step] = []
    @ObservationIgnored private var misses: [FaceCover: Int] = [:]
    @ObservationIgnored private var asked: Set<FaceCover> = []
    @ObservationIgnored private var shownAt = ContinuousClock.now
    @ObservationIgnored private var turn = 0
    private var people: FacePeople { .shared }

    var canGoBack: Bool { !steps.isEmpty }
    private var candidates: [FacePerson] { people.open + (includesSingles ? people.singles : []) }
    var left: Int { candidates.count { !people.later.contains($0.id) } }

    func start(with first: String?) async {
        guard table == nil else { return }
        isSingle = first != nil
        // The first question does not wait for the numbers of all faces.
        order = people.open.map(\.id)
        if let first { await show(first) } else { await next() }
        guard let session = Account.shared.session, let loaded = try? await FaceTable.load(session) else { return isLoading = false }
        table = loaded
        order = loaded.order(people.open.map(\.id))
        isLoading = false
        if let group { await suggest(for: group.id) } else if answered == nil, failure == nil { await next() }
    }

    func tryAgain() async { await show(failed) }

    func next() async {
        if isSingle { return isOver = true }
        let known = Dictionary(candidates.map { ($0.id, $0) }) { first, _ in first }
        let new = known.keys.filter { !order.contains($0) }.sorted { (known[$0]?.photoCount ?? 0, $1) > (known[$1]?.photoCount ?? 0, $0) }
        order = order.filter { known[$0] != nil } + new
        await show(order.first { !people.later.contains($0) })
    }

    private func show(_ id: String?) async {
        people.asked = id
        turn += 1
        let turn = turn
        var found: [Face] = []
        var failure: String?
        let person = people.person(id)
        if let person { do { found = try await people.faces(of: person.id) } catch { failure = ErrorText.text(error) } }
        guard turn == self.turn, !Task.isCancelled else { return }
        (self.failure, failed) = (failure, id)
        guard let id, let person, !found.isEmpty else { return (group, faces, rows, leftOut) = (nil, [], [], []) }
        (group, faces, rows, leftOut, problem, answered, isOver) = (person, found.map(FaceCover.init), [], [], nil, nil, false)
        shownAt = .now
        await suggest(for: id)
    }

    /// Only when one face was tapped. Going through the unknown is about new people, whoever has a name appears there while it is typed.
    private func suggest(for id: String) async {
        guard isSingle else { return rows = [] }
        let found = await Self.suggestions(table, id).filter { $0.certainty >= .likely }
        guard group?.id == id else { return }
        let new = found.compactMap { found in people.person(found.person).map { Row(person: $0, certainty: found.certainty, face: people.isLocked(found.face.fileId) ? $0.cover : FaceCover(found.face)) } }
        // What is on the screen stays where it is, others come below.
        let kept = rows.filter { row in new.contains { $0.id == row.id } }
        rows = Array((kept + new.filter { row in !kept.contains { $0.id == row.id } }).prefix(5))
    }

    @concurrent
    private nonisolated static func suggestions(_ table: FaceTable?, _ id: String) async -> [FaceTable.Suggestion] { table?.suggestions(for: id) ?? [] }

    // MARK: Answers

    func answer(_ row: Row) async {
        await answer(.existing(personId: row.person.id), String(localized: "\(count) Fotos zu \(row.person.name ?? "") hinzugefügt"), chosen: row.id)
    }

    func answer(_ action: FaceAction) async {
        switch action {
        case .existing(let id): await answer(action, String(localized: "\(count) Fotos zu \(people.person(id)?.name ?? "") hinzugefügt"), chosen: id)
        case .new(let name): await answer(action, String(localized: "\(count) Fotos zu \(name) hinzugefügt"), chosen: nil)
        case .ignore: await answer(action, String(localized: "Ausgeblendet. Du findest die Gruppe unter „Ausgeblendete“."), chosen: nil)
        }
    }

    var photoCount: Int { Set(faces.map(\.file)).count }

    /// Photos the answer is for.
    var count: Int { Set(faces.filter { !leftOut.contains($0.ref) }.map(\.file)).count }

    private func answer(_ action: FaceAction, _ text: String, chosen: String?) async {
        // A second tap that was meant for the group before.
        guard let group, !isBusy, count > 0, shownAt.duration(to: .now) > .milliseconds(300) else { return }
        let leftOut = leftOut
        let shown = rows
        isBusy = true
        defer { isBusy = false }
        do {
            let undo = try await people.change(nil) { try await $0.answerFaces(answer: FaceAnswer(groupId: group.id, leftOut: Array(leftOut), action: action)) }
            steps.append(Step(undo: undo, group: group.id, leftOut: leftOut))
            if case .ignore = action {} else { note(shown, chosen) }
            await refreshTable()
            switch action {
            case .existing(let id) where isSingle: answered = people.person(id)
            case .new where isSingle: answered = people.person(group.id)
            default: break
            }
            if answered == nil { await next() }
            // A name is quickly changed, only what disappears offers the way back.
            if case .ignore = action { tell(text) } else {
                Receipts.shared.clear()
                AccessibilityNotification.Announcement(text).post()
            }
        } catch ClientError.Conflict {
            await people.refresh()
            await refreshTable()
            await next()
            Receipts.shared.show(String(localized: "Auf einem anderen Gerät schon geändert."))
        } catch {
            problem = ErrorText.text(error)
            AccessibilityNotification.Announcement(ErrorText.text(error)).post()
        }
    }

    /// "Not Mia". The group stays.
    func reject(_ row: Row) async {
        guard let group else { return }
        await decide(String(localized: "Nicht \(row.person.name ?? "")"), removing: row) { try await $0.rejectSuggestion(groupId: group.id, personId: row.person.id) }
    }

    func markBad(_ row: Row) async {
        guard let face = row.face else { return }
        suspect = nil
        await decide(String(localized: "Dieses Bild wird nicht mehr zum Vergleichen genommen."), removing: nil) { try await $0.changeFaces(edits: [FaceEdit(face: face.ref, change: .setBad(isBad: true))]) }
    }

    func keepSuspect() { suspect = nil }

    private func decide(_ text: String, removing row: Row?, _ work: (PhotoSession) async throws -> FaceUndo) async {
        guard let group, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let undo = try await people.change(nil, work)
            steps.append(Step(undo: undo, group: group.id, leftOut: leftOut))
            if let row { rows.removeAll { $0.id == row.id } }
            await refreshTable()
            await suggest(for: group.id)
            tell(text)
        } catch { problem = ErrorText.text(error) }
    }

    private func tell(_ text: String) { Receipts.shared.show(text) { try await self.takeBack() } }

    /// Returns what to say when something has changed since then.
    func takeBack() async throws -> String? {
        guard let step = steps.last else { return nil }
        let text = try await people.takeBack(step.undo)
        steps.removeLast()
        await refreshTable()
        if !order.contains(step.group) { order.insert(step.group, at: 0) }
        await show(step.group)
        leftOut = step.leftOut.intersection(faces.map(\.ref))
        return text
    }

    func goBack() async {
        guard canGoBack, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do { Receipts.shared.show(try await takeBack() ?? String(localized: "Rückgängig gemacht")) } catch { problem = ErrorText.text(error) }
    }

    func postpone() async {
        guard let group else { return }
        people.later.insert(group.id)
        Receipts.shared.clear()
        await next()
    }

    func showPostponed() async {
        people.later = []
        await next()
    }

    func showSingles() async {
        includesSingles = true
        await next()
    }

    /// New groups were found in the background.
    func peopleChanged() async {
        guard !isBusy, !isLoading, let group else { return }
        await refreshTable()
        await suggest(for: group.id)
    }

    private func refreshTable() async {
        guard let table, let session = Account.shared.session, let new = try? await table.updated(session) else { return }
        self.table = new
    }

    /// Counts how often somebody was suggested with this picture although it was somebody else.
    private func note(_ rows: [Row], _ chosen: String?) {
        for row in rows where row.id != chosen {
            guard let face = row.face else { continue }
            misses[face, default: 0] += 1
            if misses[face, default: 0] >= 4, asked.insert(face).inserted { suspect = row }
        }
    }
}

struct FaceNamingPage: View {
    /// Asks only about this group. Without it one follows the other.
    var first: String?
    @State private var naming = FaceNaming()
    @State private var name = ""
    @State private var same: FacePerson?
    @FocusState private var isTyping: Bool
    @State private var opened: FaceCover?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var isAsked: Bool
    @Environment(PanelControl.self) private var panel

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if let person = naming.answered { FacePersonPage(person: person) } else { asking }
        }
        .task { await naming.start(with: first) }
        .onChange(of: FacePeople.shared.revision) { Task { await naming.peopleChanged() } }
        .onDisappear { FacePeople.shared.asked = nil }
        .onChange(of: naming.isOver) { if naming.isOver { panel.close() } }
    }

    private var asking: some View {
        VStack(spacing: 0) {
            PanelTop(title: "Wer ist das?") {
                if naming.canGoBack, !naming.isSingle { IconButton(icon: "arrow.uturn.backward", label: "Letzte Antwort zurücknehmen") { Task { await naming.goBack() } }.accessibilityIdentifier("faces-back") }
            }
            .accessibilityFocused($isAsked)
            ReceiptBar()
            if let group = naming.group { question(group) } else { nothing }
        }
        .swipesOutOfPanel()
        .onChange(of: naming.group?.id) { (name, same, isAsked) = ("", nil, true) }
        .alert("Diesen Namen gibt es schon. Ist das dieselbe Person?", isPresented: Binding { same != nil } set: { if !$0 { same = nil } }, presenting: same) { other in
            Button("Dieselbe Person") { Task { await naming.answer(.existing(personId: other.id)) } }
            Button("Andere Person") { [trimmed] in Task { await naming.answer(.new(name: trimmed)) } }
            Button("Abbrechen", role: .cancel) {}
        }
        .modifier(OpensFacePhoto(cover: $opened))
    }

    // MARK: Question

    private func question(_ group: FacePerson) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if !naming.isSingle { Text(naming.left == 1 ? "Letzte Person" : "Noch \(naming.left) Personen").font(.brand(15)).foregroundStyle(Theme.muted).padding(.horizontal, 16) }
                    hint.padding(.horizontal, 16)
                    pictures.padding(.horizontal, 16)
                    if let suspect = naming.suspect { doubt(suspect) }
                }
                .disabled(naming.isBusy)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 12)
                .id(group.id)
                .transition(.opacity)
            }
            .scrollDismissesKeyboard(.interactively)
            .animation(reducesMotion ? nil : .easeOut(duration: 0.2), value: group.id)
            Line()
            // Above the row of people, so that neither they nor the buttons move.
            if let problem = naming.problem { FormError(text: problem).padding(.horizontal, 16).padding(.top, 10).frame(maxWidth: 640, alignment: .leading) }
            people
            buttons
        }
    }

    /// All of them at once, so whoever does not belong is found quickly.
    private var pictures: some View {
        FaceGrid(faces: naming.faces) { face in
            FaceTile(cover: face, isLeftOut: naming.leftOut.contains(face.ref)) { naming.toggle(face) }.showsPhoto(of: face) { opened = $0 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Gruppe mit \(naming.faces.count) Fotos")
    }

    /// Both texts always take their room. Otherwise the pictures move and the next tap meets another face.
    private var hint: some View {
        let isWhole = naming.leftOut.isEmpty
        let line = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 12))
        return ZStack(alignment: .leading) {
            Hint(naming.faces.count == 1 ? "1 Foto." : "\(naming.photoCount) Fotos. Tippe auf ein Bild, das nicht passt.")
                .opacity(isWhole ? 1 : 0)
                .accessibilityHidden(!isWhole)
            line {
                Hint("\(naming.leftOut.count) ausgelassen.")
                UnderlinedButton(title: "Alle wieder dazu") { naming.leftOut = [] }
            }
            .opacity(isWhole ? 0 : 1)
            .disabled(isWhole)
            .accessibilityHidden(isWhole)
        }
        .frame(minHeight: 44)
    }

    private func doubt(_ row: FaceNaming.Row) -> some View {
        HStack(alignment: .top, spacing: 12) {
            FaceImage(cover: row.face, side: 52)
            VStack(alignment: .leading, spacing: 0) {
                Text("Dieses Bild von \(row.person.name ?? "") passt oft nicht. Nicht mehr zum Vergleichen nehmen?").font(.brand(15, .medium))
                UnderlinedButton(title: "Nicht mehr nehmen") { Task { await naming.markBad(row) } }
                UnderlinedButton(title: "Behalten") { naming.keepSuspect() }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.pale, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 16)
    }

    /// Always within reach, however many photos there are: who it could be, or who has the name that is being typed.
    @ViewBuilder
    private var people: some View {
        let typed = trimmed.isEmpty ? [] : FacePeople.shared.named.filter { ($0.name ?? "").localizedStandardContains(trimmed) }.prefix(8)
        if !(trimmed.isEmpty ? naming.rows.isEmpty : typed.isEmpty) {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    if trimmed.isEmpty { ForEach(naming.rows) { suggestion($0) } } else {
                        ForEach(typed) { person in
                            Button { Task { await naming.answer(.existing(personId: person.id)) } } label: { face(person.cover, person.name ?? "", nil) }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("\(person.name ?? ""), \(person.photoCount) Fotos"))
                                .accessibilityIdentifier("face-match")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            .scrollIndicators(.hidden)
            .disabled(naming.isBusy || naming.count == 0)
            .frame(maxWidth: 640)
        }
    }

    private func face(_ cover: FaceCover?, _ name: String, _ detail: LocalizedStringKey?) -> some View {
        VStack(spacing: 2) {
            FaceImage(cover: cover, side: 56)
            Text(name).font(.brand(14, .medium, relativeTo: .footnote)).lineLimit(1).padding(.top, 2)
            if let detail { Text(detail).font(.brand(12, relativeTo: .caption)).foregroundStyle(Theme.muted).lineLimit(2).multilineTextAlignment(.center) }
        }
        .frame(width: typeSize.isAccessibilitySize ? 150 : 92)
        .contentShape(.rect)
    }

    private func suggestion(_ row: FaceNaming.Row) -> some View {
        let name = row.person.name ?? ""
        return Button { Task { await naming.answer(row) } } label: { face(row.face, name, row.certainty.text) }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Nicht \(name)", systemImage: "person.slash") { Task { await naming.reject(row) } }
                Button("Schlechtes Vergleichsbild", systemImage: "eye.slash") { Task { await naming.markBad(row) } }
                if row.face != nil { Button("Vergleichsbild zeigen", systemImage: "photo") { opened = row.face } }
            }
            .accessibilityLabel(Text("\(name), \(Text(row.certainty.text)), \(row.person.photoCount) Fotos"))
            .accessibilityAction(named: "Nicht \(name)") { Task { await naming.reject(row) } }
            .accessibilityAction(named: "Schlechtes Vergleichsbild") { Task { await naming.markBad(row) } }
            .accessibilityAction(named: "Vergleichsbild zeigen") { opened = row.face }
            .accessibilityIdentifier("face-suggestion")
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                TextField("Name", text: $name, prompt: Text("Name eingeben").foregroundStyle(Theme.muted))
                    .font(.brand(17))
                    .focused($isTyping)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(save)
                    .padding(.leading, 18)
                    .frame(minHeight: 56)
                    .accessibilityIdentifier("face-name-field")
                if !trimmed.isEmpty {
                    Button(action: save) { Text("Sichern").font(.brand(16, .semibold)).padding(.horizontal, 18).frame(minHeight: 56).contentShape(.rect) }
                        .buttonStyle(.plain)
                        .disabled(naming.isBusy)
                        .accessibilityIdentifier("face-save")
                }
            }
            .background(Theme.pale, in: .rect(cornerRadius: 16))
            // The keyboard needs the room.
            if !isTyping {
                HStack(spacing: 8) {
                    Button { Task { await naming.answer(.ignore) } } label: { Text("Kenne ich nicht").frame(maxWidth: .infinity) }
                        .buttonStyle(QuietButtonStyle()).accessibilityIdentifier("face-ignore")
                    if !naming.isSingle { TextButton(title: "Später", id: "face-later") { Task { await naming.postpone() } } }
                }
                .disabled(naming.isBusy)
            }
        }
        .disabled(naming.count == 0)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 640)
    }

    private func save() {
        guard !trimmed.isEmpty, !naming.isBusy else { return }
        isTyping = false
        if let known = FacePeople.shared.named.first(where: { $0.name?.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) { same = known } else {
            Task { [trimmed] in await naming.answer(.new(name: trimmed)) }
        }
    }

    // MARK: Nothing to ask

    @ViewBuilder
    private var nothing: some View {
        let people = FacePeople.shared
        ScrollView {
            VStack(spacing: 12) {
                if let failure = naming.failure { LoadFailed(text: failure) { Task { await naming.tryAgain() } } } else if naming.isLoading { ProgressView().frame(minHeight: 200) } else if !people.later.isEmpty {
                    EmptyMessage(icon: "clock", title: "Fertig für heute", message: "\(people.later.count) Gruppen hast du auf später gelegt.").frame(minHeight: 260)
                    Button("Jetzt ansehen") { Task { await naming.showPostponed() } }.buttonStyle(PrimaryButtonStyle())
                } else if FaceIndex.shared.isOn, FaceIndex.shared.status != .done {
                    EmptyMessage(icon: "person.crop.circle.badge.questionmark", title: "Gesichter werden gesucht", message: "Sobald jemand auf mehreren Fotos ist, fragen wir hier nach dem Namen.").frame(minHeight: 260)
                    FaceProgressView()
                } else {
                    EmptyMessage(icon: "checkmark.circle", title: people.named.isEmpty ? "Keine Gesichter gefunden" : "Alle haben einen Namen", message: people.named.isEmpty ? "Gruppen entstehen, sobald jemand auf mehreren Fotos gut zu sehen ist." : "Kommen neue Personen dazu, fragen wir wieder.").frame(minHeight: 260)
                    if !naming.includesSingles, !people.singles.isEmpty { TextButton(title: "Nur einmal Gesehene ansehen", id: "faces-singles") { Task { await naming.showSingles() } } }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: people.revision) { if !naming.isBusy, !naming.isLoading, naming.group == nil { Task { await naming.next() } } }
    }
}

extension FaceNaming {
    func toggle(_ face: FaceCover) { if leftOut.remove(face.ref) == nil { leftOut.insert(face.ref) } }
}

extension FaceTable.Certainty {
    var text: LocalizedStringKey {
        switch self {
        case .veryLikely: "Sehr wahrscheinlich"
        case .likely: "Wahrscheinlich"
        case .maybe: "Vielleicht"
        case .unlikely: "Unwahrscheinlich"
        }
    }
}
