import PhotoClient
import SwiftUI

/// The password again, before something that cannot be undone.
struct ConfirmForm: View {
    let then: () async throws -> Void
    @Environment(Account.self) private var account
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            FormField(label: "Passwort", text: $password, kind: .password, id: "confirm-password")
            WorkButton(title: "Bestätigen", isEnabled: !password.isEmpty, id: "confirm") {
                guard let session = await account.openSession() else { throw ClientError.Unauthorized }
                do {
                    if let request = try await session.confirm(password: password) {
                        let answer = try await SignInDialogs.shared.answer(request, server: account.serverURL)
                        try await session.confirmPasskey(challengeId: request.challengeId, credentialJson: answer)
                    }
                } catch ClientError.WrongPassword { throw WrongPassword() }
                password = ""
                try await then()
            }
        }
    }

    private struct WrongPassword: LocalizedError { var errorDescription: String? { String(localized: "Dieses Passwort stimmt nicht.") } }
}

struct ConfirmCard: View {
    let then: () -> Void
    @Environment(PanelControl.self) private var panel

    var body: some View {
        CardPage(title: "Passwort bestätigen") {
            VStack(alignment: .leading, spacing: 16) {
                Hint("Das lässt sich nicht rückgängig machen. Bestätige, dass du es bist.")
                ConfirmForm { panel.close(then: then) }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }
}

struct AccountPage: View {
    let open: (MenuView.Page) -> Void
    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine
    @Environment(PanelControl.self) private var panel
    @State private var info: AccountInfo?
    @State private var asksToSignOut = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: account.email).font(.brand(17, .semibold))
                Text(verbatim: account.serverURL).font(.brand(15)).foregroundStyle(Theme.muted)
                if let info {
                    let used = Int64(clamping: info.usedBytes).formatted(.byteCount(style: .file))
                    if let quota = info.quotaBytes {
                        Text("\(used) von \(Int64(clamping: quota).formatted(.byteCount(style: .file))) belegt").font(.brand(15)).foregroundStyle(Theme.muted)
                    } else {
                        Text("\(used) belegt").font(.brand(15)).foregroundStyle(Theme.muted)
                    }
                }
                if let number = account.session?.accountId() {
                    Text("Kontonummer").font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted).padding(.top, 8)
                    AccountNumber(number: number)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.pale, in: .rect(cornerRadius: 16))
            .padding(.horizontal, 16)
            if account.isUsable {
                RowGroup(title: "Recovery Key") {
                    row("key", "Recovery Key ansehen", .words)
                    row("arrow.triangle.2.circlepath", "Neuen Recovery Key erstellen", .newKey)
                    row("person.badge.shield.checkmark", "Vertrauensperson", .trusted)
                }
                RowGroup(title: "Anmeldung") {
                    row("laptopcomputer.and.iphone", "Angemeldete Geräte", .devices)
                    row("lock", "Passwort ändern", .password)
                    if SignInDialogs.canUsePasskeys(with: account.serverURL) || info?.passkeys.isEmpty == false { row("person.badge.key", "Passkeys", .passkeys) }
                    if info?.sso != nil { row("building.2", "Anmelden mit deiner Organisation", .organization) }
                }
            }
            RowGroup {
                Button { asksToSignOut = true } label: { RowLabel(icon: "rectangle.portrait.and.arrow.right", title: "Abmelden", leadsSomewhere: false) }
                    .accessibilityIdentifier("sign-out")
                if account.isUsable {
                    Button { open(.deleteAccount) } label: { RowLabel(icon: "trash", title: "Konto löschen").foregroundStyle(Theme.danger) }.accessibilityIdentifier("delete-account")
                }
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 16)
        .buttonStyle(.plain)
        .task { info = try? await account.openSession()?.account() }
        .alert("Abmelden?", isPresented: $asksToSignOut) {
            Button("Abmelden", role: .destructive) { Task { await account.signOut(); panel.close() } }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            engine.unsaved.isEmpty
                ? Text("Die Fotos auf diesem Gerät bleiben. Was nur in der Sicherung liegt, siehst du hier erst wieder nach dem Anmelden.")
                : Text("\(engine.unsaved.count) Fotos sind noch nicht gesichert und bleiben nur auf diesem Gerät. Was nur in der Sicherung liegt, siehst du hier erst wieder nach dem Anmelden.")
        }
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, _ page: MenuView.Page) -> some View {
        Button { open(page) } label: { RowLabel(icon: icon, title: title) }.accessibilityIdentifier("account-\(page)")
    }
}

struct DevicesPage: View {
    @Environment(Account.self) private var account
    @State private var devices: [DeviceSession]?
    @State private var errorMessage: String?
    @State private var leaving: DeviceSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage { FormError(text: errorMessage).padding(16) }
            if let devices {
                RowGroup {
                    ForEach(devices, id: \.id) { device in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.deviceName.isEmpty ? String(localized: "Unbenanntes Gerät") : device.deviceName).font(.brand(16, .medium))
                                Group {
                                    if device.isCurrent { Text("Dieses Gerät") } else { Text("Zuletzt benutzt: \(Date(milliseconds: device.lastUsedAt).formatted(date: .abbreviated, time: .shortened))") }
                                }
                                .font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                            }
                            Spacer(minLength: 0)
                            if !device.isCurrent {
                                Button { leaving = device } label: { Text("Abmelden").font(.brand(15, .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(device.deviceName) abmelden")
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(minHeight: 56)
                    }
                }
                .padding(.top, 8)
            } else if errorMessage == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .task { await load() }
        .alert("Gerät abmelden?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), presenting: leaving) { device in
            Button("Abmelden", role: .destructive) { signOut(device) }
            Button("Abbrechen", role: .cancel) {}
        } message: { device in
            Text("„\(device.deviceName)“ kommt erst mit dem Passwort wieder in dein Konto.")
        }
    }

    private func load() async {
        do {
            devices = try await account.openSession()?.devices()
            errorMessage = nil
        } catch { errorMessage = ErrorText.text(error) }
    }

    private func signOut(_ device: DeviceSession) {
        Task {
            do { try await account.openSession()?.signOutDevice(id: device.id) } catch {
                errorMessage = ErrorText.text(error)
                return
            }
            await load()
        }
    }
}

/// Runs a change, and asks for the password first if the server wants that.
private struct Confirmed<Content: View>: View {
    @Binding var isAsking: Bool
    let work: () async throws -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isAsking {
                Hint("Bestätige zuerst dein jetziges Passwort.")
                ConfirmForm(then: work)
            } else { content }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

struct PasswordPage: View {
    let done: () -> Void
    @Environment(Account.self) private var account
    @State private var password = ""
    @State private var isAsking = true

    var body: some View {
        Confirmed(isAsking: $isAsking, work: { isAsking = false }) {
            Hint("Alle anderen Geräte werden abgemeldet. Dein Recovery Key bleibt gleich.")
            FormField(label: "Neues Passwort", text: $password, kind: .newPassword, note: "Mindestens 10 Zeichen. Ein paar zufällige Wörter sind sicher und leicht zu merken.", id: "new-password")
            WorkButton(title: "Passwort ändern", isEnabled: password.count >= 10, id: "change-password") {
                do { try await account.openSession()?.changePassword(newPassword: password) } catch ClientError.RecentLoginRequired {
                    isAsking = true
                    return
                }
                try await account.keepSession()
                done()
            }
        }
    }
}

struct PasskeysPage: View {
    @Environment(Account.self) private var account
    @State private var passkeys: [PasskeyInfo]?
    @State private var errorMessage: String?
    @State private var isAsking = false
    @State private var next: () async throws -> Void = {}

    var body: some View {
        Confirmed(isAsking: $isAsking, work: { isAsking = false; try await next() }) {
            Hint("Mit einem Passkey reicht das Passwort allein nicht mehr zum Anmelden.")
            if let errorMessage { FormError(text: errorMessage) }
            ForEach(passkeys ?? [], id: \.id) { passkey in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(passkey.name).font(.brand(16, .medium))
                        Text(Date(milliseconds: passkey.createdAt), format: .dateTime.day().month().year()).font(.brand(14, relativeTo: .footnote)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                    Button { run { try await account.openSession()?.removePasskey(id: passkey.id) } } label: { Text("Entfernen").font(.brand(15, .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Passkey \(passkey.name) entfernen")
                }
            }
            if SignInDialogs.canUsePasskeys(with: account.serverURL) {
                Button { run(add) } label: { Text("Passkey hinzufügen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle())
            } else {
                Hint("Neue Passkeys für diesen Server legst du im Browser an.")
            }
        }
        .task { await load() }
    }

    private func load() async {
        do { passkeys = try await account.openSession()?.account().passkeys } catch { errorMessage = ErrorText.text(error) }
    }

    private func add() async throws {
        guard let session = await account.openSession() else { throw ClientError.Unauthorized }
        let request = try await session.startAddingPasskey()
        let answer = try await SignInDialogs.shared.create(request, server: account.serverURL)
        try await session.finishAddingPasskey(challengeId: request.challengeId, name: UIDevice.current.name, credentialJson: answer)
    }

    private func run(_ work: @escaping () async throws -> Void) {
        errorMessage = nil
        Task {
            do { try await work() } catch ClientError.RecentLoginRequired {
                next = { try await work(); await load() }
                isAsking = true
            } catch is CancellationError {
            } catch { errorMessage = ErrorText.text(error) }
            await load()
        }
    }
}

/// Signing in through the service of the operator. It proves who somebody is and never opens the photos.
struct OrganizationPage: View {
    @Environment(Account.self) private var account
    @State private var status: SsoStatus?
    @State private var isAsking = false
    @State private var errorMessage: String?

    var body: some View {
        Confirmed(isAsking: $isAsking, work: change) {
            if let errorMessage { FormError(text: errorMessage) }
            if let status {
                Hint(status.isAllowed
                    ? "Du kannst dich mit dem Konto deiner Organisation anmelden. Die Fotos öffnet trotzdem nur dein Passwort oder dein Recovery Key."
                    : "Zum Anmelden brauchst du dein Passwort. Das Konto deiner Organisation reicht nicht.")
                if status.isAllowed { Text(status.isLinked ? "Schon einmal benutzt" : "Noch nie benutzt").font(.brand(16, .medium)).accessibilityIdentifier("sso-state") }
                WorkButton(title: status.isAllowed ? "Ausschalten" : "Einschalten", id: "sso-change") {
                    do { try await change() } catch ClientError.RecentLoginRequired { isAsking = true }
                }
            } else if errorMessage == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
        }
        .task { await load() }
    }

    private func change() async throws {
        guard let status else { return }
        try await account.signedIn().setSsoAllowed(isAllowed: !status.isAllowed)
        isAsking = false
        await load()
    }

    private func load() async {
        do { status = try await account.signedIn().account().sso } catch { errorMessage = ErrorText.text(error) }
    }
}

struct DeleteAccountPage: View {
    let done: () -> Void
    @Environment(Account.self) private var account
    @Environment(BackupEngine.self) private var engine
    @State private var understands = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Hint("Dein Konto und alle Fotos in der Sicherung werden endgültig gelöscht. Die Fotos auf diesem Gerät bleiben.")
            if let count = account.snapshot?.library.count, count > 0 { Text("\(count) Fotos liegen in der Sicherung.").font(.brand(16, .semibold)) }
            Toggle("Ich weiß, dass ich das nicht rückgängig machen kann", isOn: $understands).font(.brand(16, .medium)).accessibilityIdentifier("understands")
            if understands {
                ConfirmForm {
                    try await account.deleteAccount()
                    done()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}
