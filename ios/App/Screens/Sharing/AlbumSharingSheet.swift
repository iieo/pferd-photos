import PhotoClient
import SwiftUI

/// Everything about who sees an album: people, links and the television.
struct AlbumSharingSheet: View {
    enum Page: Hashable {
        case invite, person(String), compare(String, AlbumRole?), newLink, link(SharedLink), television, running(String), automatic
    }

    let album: Album
    /// After leaving the album there is nothing left to show.
    let gone: () -> Void
    @Environment(PhotoLibrary.self) private var library
    @Environment(Account.self) private var account
    @Environment(\.dismiss) private var dismiss
    @State private var pages: [Page]
    @State private var links: [SharedLink]?
    @State private var linksProblem: String?
    @State private var asksToLeave = false

    init(album: Album, first: Page? = nil, gone: @escaping () -> Void) {
        self.album = album
        self.gone = gone
        _pages = State(initialValue: first.map { [$0] } ?? [])
    }

    private var current: Album { library.albums.first { $0.id == album.id } ?? album }

    var body: some View {
        SheetPage(title: title, isLong: isLong, page: pages, back: pages.isEmpty ? nil : { pages.removeLast() }) { content }
            .task(id: account.lastSync) { await loadLinks() }
    }

    private var isLong: Bool {
        switch pages.last {
        case .invite, .person, .running, .television: false
        default: true
        }
    }

    private var title: LocalizedStringKey {
        switch pages.last {
        case nil: current.isOwn ? "Album teilen" : "Geteiltes Album"
        case .invite: "Person einladen"
        case .person: "Person"
        case .compare: "Sicherheitscode"
        case .newLink: "Neuer Link"
        case .link: "Link"
        case .television, .running: "Fernseher"
        case .automatic: "Automatisch teilen"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch pages.last {
        case nil: current.isOwn ? AnyView(own) : AnyView(foreign)
        case .invite:
            InvitePage(album: current) { contact, role in
                pages = contact.trust == .verified ? [] : [.compare(contact.accountId, role)]
            }
        case .person(let id):
            if let person = current.people.first(where: { $0.accountId == id }) {
                PersonPage(person: person, album: current) { pages.append(.compare(id, nil)) } done: { pages = [] }
            } else { Hint("Diese Person ist nicht mehr dabei.").padding(16) }
        case .compare(let id, let role):
            if let role { InviteAfterCode(personID: id, album: current, role: role) { pages = [] } } else {
                VStack(alignment: .leading, spacing: 8) {
                    if !current.isOwn { NameRow(id: id) }
                    SafetyCodeView(personID: id)
                }
            }
        case .newLink: NewLinkPage(album: current) { pages = [.link($0)] }
        case .link(let link):
            LinkPage(link: links?.first { $0.id == link.id } ?? link) {
                // The list of the server comes a moment later.
                links?.removeAll { $0.id == link.id }
                pages = []
            } another: { pages = [.newLink] }
        case .television: TelevisionPage(album: current) { pages = [] }
        case .running(let code):
            if let running = TelevisionStore.shared.all.first(where: { $0.code == code }) { RunningTelevisionPage(running: running) { pages = [] } }
        case .automatic: AutoSharePage(album: current) { pages = [] }
        }
    }

    // MARK: Own album

    private var own: some View {
        VStack(alignment: .leading, spacing: 0) {
            AlbumWarnings(album: current) { pages.append(.compare($0, nil)) }
            Hint("Der Aufnahmeort wird nie mitgeschickt.").padding(.horizontal, 16).padding(.vertical, 6)
            SectionTitle(text: "Personen")
            ForEach(current.people, id: \.accountId) { person in
                Button { pages.append(.person(person.accountId)) } label: {
                    DetailRow(icon: "person", title: Text(verbatim: account.name(of: person)), detail: note(person), isWarning: person.isUnexpected || person.trust == .changed)
                }
                .accessibilityIdentifier("person-\(person.email)")
                Line()
            }
            Button { pages.append(.invite) } label: { RowLabel(icon: "person.badge.plus", title: "Person einladen") }.accessibilityIdentifier("invite-person")
            SectionTitle(text: "Links").padding(.top, 10)
            if let linksProblem { Text(linksProblem).font(.brand(15)).foregroundStyle(Theme.muted).padding(.horizontal, 16).padding(.bottom, 6) }
            ForEach(links ?? [], id: \.id) { link in
                Button { pages.append(.link(link)) } label: {
                    DetailRow(icon: "link", title: Text(verbatim: link.name), detail: Text(link.summary), isWarning: link.isTampered)
                }
                .accessibilityIdentifier("link-\(link.label)")
                Line()
            }
            if (links?.count ?? 0) >= 100 { Hint("Mehr als 100 Links gehen nicht. Beende zuerst einen.").padding(.horizontal, 16).padding(.vertical, 8) } else { Button { pages.append(.newLink) } label: { RowLabel(icon: "link.badge.plus", title: "Link erstellen") }.accessibilityIdentifier("new-link") }
            SectionTitle(text: "Mehr").padding(.top, 10)
            ForEach(TelevisionStore.shared.running(for: album.id)) { running in
                Button { pages.append(.running(running.code)) } label: { DetailRow(icon: "tv.fill", title: Text("Läuft auf dem Fernseher"), detail: Text("bis \(running.until.formatted(date: .omitted, time: .shortened))")) }.accessibilityIdentifier("tv-running")
                Line()
            }
            Button { pages.append(.television) } label: { RowLabel(icon: "tv", title: "Auf dem Fernseher zeigen") }.accessibilityIdentifier("tv")
            Line()
            automatic
        }
        .buttonStyle(.plain)
    }

    private var automatic: some View {
        Button { pages.append(.automatic) } label: { RowLabel(icon: "rectangle.stack.badge.play", title: "Automatisch teilen", value: AutoSharing.shared.rule(for: album.id) == nil ? String(localized: "Aus") : String(localized: "An")) }.accessibilityIdentifier("auto-share")
    }

    /// With an own name the address moves to the second line.
    private func note(_ person: AlbumMember) -> Text {
        account.names[person.accountId] == nil ? person.note : Text("\(Text(verbatim: Account.address(person.email))) · \(person.note)")
    }

    private func loadLinks() async {
        guard current.isOwn else { return }
        do {
            links = try await account.signedIn().links().filter { $0.albumId == album.id }
            linksProblem = nil
        } catch { if links == nil { linksProblem = ErrorText.text(error) } }
    }

    // MARK: Album of somebody else

    private var foreign: some View {
        VStack(alignment: .leading, spacing: 0) {
            AlbumWarnings(album: current) { pages.append(.compare($0, nil)) }
            ForEach(current.people, id: \.accountId) { person in
                Button { pages.append(.compare(person.accountId, nil)) } label: {
                    DetailRow(icon: "person", title: Text(verbatim: account.name(of: person)), detail: note(person), isWarning: person.trust == .changed)
                }
                Line()
            }
            Hint(current.role == .contributor ? "Du kannst eigene Fotos hinzufügen und wieder herausnehmen. Der Aufnahmeort wird nie mitgeschickt." : "Du kannst dieses Album ansehen.").padding(16)
            if current.canAdd {
                automatic
                Line()
            }
            Button { asksToLeave = true } label: { RowLabel(icon: "rectangle.portrait.and.arrow.right", title: "Album verlassen", leadsSomewhere: false).foregroundStyle(Theme.danger) }
                .accessibilityIdentifier("leave-album")
        }
        .buttonStyle(.plain)
        .confirmationDialog("Album verlassen?", isPresented: $asksToLeave, titleVisibility: .visible) {
            Button("Verlassen", role: .destructive) {
                Task {
                    do {
                        try await account.leaveAlbum(album.id)
                        dismiss()
                        gone()
                    } catch { linksProblem = ErrorText.text(error) }
                }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Du siehst das Album dann nicht mehr. Wieder hinein kommst du nur mit einer neuen Einladung.") }
        .alert("Das hat nicht geklappt", isPresented: Binding(get: { linksProblem != nil }, set: { if !$0 { linksProblem = nil } })) { Button("OK", role: .cancel) {} } message: { Text(linksProblem ?? "") }
    }
}

/// What is wrong with an album and what helps, wherever the album is shown.
struct AlbumWarnings: View {
    let album: Album
    let compare: (String) -> Void
    @Environment(Account.self) private var account

    var body: some View {
        if album.isOwnerChanged {
            NoticeCard(title: String(localized: "Dieses Album ist gesperrt"), text: String(localized: "Die Person, der es gehört, hat einen neuen Schlüssel oder eine neue Adresse. Vergleicht den Sicherheitscode, dann öffnet es sich wieder.")) {
                UnderlinedButton(title: "Sicherheitscode vergleichen") { compare(album.ownerID) }
            }
        } else if album.isOwn {
            ForEach(album.changedPeople, id: \.accountId) { person in
                NoticeCard(title: String(localized: "\(account.fullName(of: person.accountId, person.email)) hat einen neuen Schlüssel"), text: String(localized: "Diese Person sieht nichts Neues in diesem Album, bis ihr den Sicherheitscode verglichen habt.")) {
                    UnderlinedButton(title: "Sicherheitscode vergleichen") { compare(person.accountId) }
                }
            }
        }
        if album.isFull {
            NoticeCard(title: String(localized: "Dieses Album ist voll"), text: album.isOwn ? String(localized: "Neue Fotos kommen erst hinein, wenn du andere herausnimmst. Gesichert sind sie trotzdem.") : String(localized: "Neue Fotos kommen erst hinein, wenn andere herausgenommen werden. In deiner Sicherung sind deine trotzdem.")) {}
        }
        if account.unsentAlbums.contains(album.id) { NoticeCard(title: String(localized: "Nicht alles ist angekommen"), text: CommentsSheet.unsent) {} }
        if album.hold != nil { AlbumHoldCard(album: album) } else if account.tamperedAlbums.contains(album.id) {
            NoticeCard(title: String(localized: "Hier stimmt etwas nicht"), text: AlbumHoldCard.text(album.people.contains(where: \.isUnexpected) ? .unexpectedMembers : .olderState)) {}
        }
    }
}

private struct InvitePage: View {
    let album: Album
    let found: (Contact, AlbumRole) -> Void
    @Environment(Account.self) private var account
    @State private var email = ""
    @State private var role = AlbumRole.viewer
    @State private var contact: Contact?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            FormField(label: "E-Mail-Adresse", text: $email, kind: .person, note: "Die Person braucht ein Konto auf diesem Server.", id: "person-email")
            RolePicker(role: $role)
            if let contact, contact.trust == .verified {
                Label("Der Sicherheitscode ist verglichen", systemImage: "checkmark.circle").font(.brand(16, .medium))
                SafeShareButton(title: "Einladen", id: "send-invite") {
                    try await account.invite(contact.accountId, to: album.id, role, leaveOutUnsafe: $0)
                    found(contact, role)
                }
            } else {
                WorkButton(title: "Weiter", isEnabled: email.contains("@"), id: "find-person") {
                    let person = try await account.findPerson(email)
                    guard !album.people.contains(where: { $0.accountId == person.accountId && !$0.isUnexpected }) else { throw AlreadyIn() }
                    if person.trust == .verified { contact = person } else { found(person, role) }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .onChange(of: email) { contact = nil }
    }

    private struct AlreadyIn: LocalizedError { var errorDescription: String? { String(localized: "Diese Person ist schon dabei.") } }
}

/// Offers to compare before the first photo is shared.
private struct InviteAfterCode: View {
    let personID: String
    let album: Album
    let role: AlbumRole
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var isReady = false

    var body: some View {
        if isReady {
            VStack(alignment: .leading, spacing: 16) {
                Hint(role == .viewer ? "Die Person sieht alle Fotos in „\(album.title)“." : "Die Person sieht alle Fotos in „\(album.title)“ und kann eigene hinzufügen.")
                SafeShareButton(title: "Einladen", id: "send-invite") {
                    try await account.invite(personID, to: album.id, role, leaveOutUnsafe: $0)
                    done()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        } else {
            SafetyCodeView(personID: personID, skip: { isReady = true }, done: { isReady = true })
        }
    }
}

private struct PersonPage: View {
    let person: AlbumMember
    let album: Album
    let compare: () -> Void
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var role: AlbumRole
    @State private var asksToRemove = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    init(person: AlbumMember, album: Album, compare: @escaping () -> Void, done: @escaping () -> Void) {
        (self.person, self.album, self.compare, self.done) = (person, album, compare, done)
        _role = State(initialValue: person.role)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                PersonHeader(id: person.accountId, email: person.email)
                if let errorMessage { FormError(text: errorMessage) }
                if person.isUnexpected {
                    Hint("Du hast diese Person nicht hinzugefügt, aber der Server nennt sie. Sie bekommt nichts Neues zu sehen. Entferne sie und frage den Betreiber nach dem Grund.")
                } else if person.trust != .changed {
                    RolePicker(role: $role)
                    if role != person.role {
                        SafeShareButton(title: "Übernehmen", id: "change-role") {
                            try await account.invite(person.accountId, to: album.id, role, leaveOutUnsafe: $0)
                            done()
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Button(action: compare) { RowLabel(icon: "lock.shield", title: "Sicherheitscode", value: person.trust == .verified ? String(localized: "Verglichen") : person.trust == .changed ? String(localized: "Geändert") : String(localized: "Nicht verglichen")) }
                .accessibilityIdentifier("person-code")
            Line()
            NameRow(id: person.accountId)
            Line()
            Button { asksToRemove = true } label: { RowLabel(icon: "person.badge.minus", title: isWorking ? "Bitte warten" : "Aus dem Album entfernen", leadsSomewhere: false).foregroundStyle(Theme.danger) }
                .disabled(isWorking)
                .accessibilityIdentifier("remove-person")
        }
        .buttonStyle(.plain)
        .confirmationDialog("Person entfernen?", isPresented: $asksToRemove, titleVisibility: .visible) {
            Button("Entfernen", role: .destructive) { remove(withComments: false) }
            Button("Entfernen und Kommentare löschen", role: .destructive) { remove(withComments: true) }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Diese Person kann das Album nicht mehr öffnen und sieht nichts Neues. Was sie schon gesichert hat, behält sie.") }
    }

    private func remove(withComments: Bool) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await account.remove(person.accountId, fromAlbum: album.id, withComments: withComments)
                done()
            } catch { errorMessage = ErrorText.text(error) }
        }
    }
}
