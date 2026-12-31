import PhotoClient
import SwiftUI

/// Something to do with somebody, chosen in the menu of the page or by holding a picture.
struct PersonTask: Hashable, Identifiable {
    enum Action { case name, cover, more, merge, show, removeName, hide }

    let person: FacePerson
    let action: Action
    var id: Self { self }

    fileprivate var isPage: Bool {
        switch action {
        case .name, .cover, .more, .merge: true
        case .show, .removeName, .hide: false
        }
    }
}

/// The same choices with the same words, wherever somebody is shown.
struct PersonMenuItems: View {
    let person: FacePerson
    @Binding var task: PersonTask?

    var body: some View {
        button(person.name == nil ? "Name geben" : "Name bearbeiten", "pencil", .name)
        button("Profilbild anpassen", "person.crop.square", .cover)
        if person.name != nil { button("Weitere Fotos finden", "plus.circle", .more) }
        button("Mit anderer Person zusammenführen", "arrow.triangle.merge", .merge)
        if person.name != nil { button("Name löschen", "trash", .removeName, role: .destructive) }
        if person.isHidden { button("Wieder zeigen", "eye", .show) } else { button("Person ausblenden", "eye.slash", .hide, role: .destructive) }
    }

    private func button(_ title: LocalizedStringKey, _ icon: String, _ action: PersonTask.Action, role: ButtonRole? = nil) -> some View {
        Button(title, systemImage: icon, role: role) { task = PersonTask(person: person, action: action) }
    }
}

extension View {
    /// What can be done with somebody without opening the page first. Needs `personTasks` on the screen around it.
    func personMenu(_ person: FacePerson, _ task: Binding<PersonTask?>) -> some View {
        contextMenu { PersonMenuItems(person: person, task: task) }
    }

    /// Pages and questions for what was chosen. `followed` gets whom a page of one person goes on with.
    func personTasks(_ task: Binding<PersonTask?>, followed: ((String) -> Void)? = nil, added: @escaping () -> Void = {}, hidden: @escaping () -> Void = {}) -> some View {
        modifier(PersonTasks(task: task, followed: followed, added: added, hidden: hidden))
    }
}

private struct PersonTasks: ViewModifier {
    @Binding var task: PersonTask?
    let followed: ((String) -> Void)?
    let added: () -> Void
    let hidden: () -> Void
    @State private var problem: String?
    private var people: FacePeople { .shared }

    func body(content: Content) -> some View {
        content
            .fullPage(item: $task.only { $0.isPage }) { page($0) }
            .alert("Name löschen?", isPresented: asks(.removeName), presenting: task) { task in
                Button("Name löschen", role: .destructive) { run { try await people.removeName(of: task.person) } }
                Button("Abbrechen", role: .cancel) {}
            } message: { Text("Die Fotos von \($0.person.name ?? "") bleiben. Du kannst später wieder einen Namen geben.") }
            .alert("Person ausblenden?", isPresented: asks(.hide), presenting: task) { task in
                Button("Ausblenden", role: .destructive) {
                    run {
                        try await people.setHidden(task.person, true)
                        hidden()
                    }
                }
                Button("Abbrechen", role: .cancel) {}
            } message: { _ in Text("Die Fotos bleiben. Unter „Personen“ findest du ganz unten „Ausgeblendete“, dort kannst du die Person wieder zeigen.") }
            .problemAlert($problem)
            .onChange(of: task) {
                guard let task, task.action == .show else { return }
                self.task = nil
                run { try await people.setHidden(task.person, false) }
            }
    }

    private func asks(_ action: PersonTask.Action) -> Binding<Bool> {
        Binding { task?.action == action } set: { if !$0, task?.action == action { task = nil } }
    }

    @ViewBuilder
    private func page(_ task: PersonTask) -> some View {
        let person = task.person
        switch task.action {
        case .name where person.name == nil && followed == nil: FaceNamingPage(first: person.id)
        case .name:
            FaceNamePage(title: person.name == nil ? "Name geben" : "Name bearbeiten", photoCount: person.photoCount, person: person) { action in
                let id = try await people.rename(person, action)
                if id != person.id { followed?(id) }
            }
        case .cover: FaceCoverPage(person: person)
        case .more: FaceMorePage(person: person, saved: added)
        case .merge: FaceMergePage(person: person) { if $0 != person.id { followed?($0) } }
        case .show, .removeName, .hide: EmptyView()
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        Task { do { try await work() } catch { problem = ErrorText.text(error) } }
    }
}

extension FacePeople {
    /// Returns whom the page goes on with.
    func rename(_ person: FacePerson, _ action: FaceAction) async throws -> String {
        switch action {
        case .new(let name): try await change(nil) { try await $0.renamePerson(personId: person.id, name: name) }
        case .existing(let other):
            try await change(String(localized: "Mit \(self.person(other)?.name ?? "") zusammengeführt")) { try await $0.mergePeople(fromId: person.id, intoId: other, name: nil) }
            return other
        case .ignore: break
        }
        return person.id
    }

    func removeName(of person: FacePerson) async throws {
        try await change(String(localized: "Name \(person.name ?? "") gelöscht")) { try await $0.renamePerson(personId: person.id, name: "") }
    }

    func setHidden(_ person: FacePerson, _ isHidden: Bool) async throws {
        let text = isHidden ? String(localized: "\(person.name ?? String(localized: "Ohne Namen")) ausgeblendet") : String(localized: "Wieder eingeblendet")
        try await change(text) { try await $0.setPersonIgnored(personId: person.id, isIgnored: isHidden) }
    }
}
