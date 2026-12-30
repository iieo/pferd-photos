import AuthenticationServices
import PhotoClient

/// What went wrong and what helps, for people. Details of the server never appear here.
nonisolated enum ErrorText {
    static func text(_ error: any Error) -> String {
        switch error {
        case let error as ClientError: text(error)
        case let error as AssetExport.Failure: text(error)
        case is CancellationError: String(localized: "Abgebrochen.")
        case let error as any LocalizedError where error.errorDescription != nil: error.localizedDescription
        case let error as ASAuthorizationError where error.code == .failed: String(localized: "Der Passkey konnte nicht benutzt werden. Prüfe, ob er auf diesem Gerät vorhanden ist.")
        default: (error as NSError).localizedDescription
        }
    }

    private static func text(_ error: AssetExport.Failure) -> String {
        switch error {
        case .gone: String(localized: "Dieses Foto gibt es nicht mehr.")
        case .notDownloaded: String(localized: "Das Original liegt nur in iCloud und lässt sich gerade nicht laden. Prüfe deine Internetverbindung.")
        case .unreadable: String(localized: "Diese Datei lässt sich nicht lesen.")
        case .deviceFull: String(localized: "Auf diesem Gerät ist zu wenig Speicher frei.")
        }
    }

    private static func text(_ error: ClientError) -> String {
        switch error {
        case .Network: String(localized: "Der Server ist nicht erreichbar. Prüfe deine Internetverbindung und versuche es noch einmal.")
        case .InsecureUrl: String(localized: "Diese Adresse ist nicht verschlüsselt. Sie muss mit https beginnen.")
        case .Unauthorized: String(localized: "Du bist nicht mehr angemeldet. Melde dich im Menü neu an.")
        case .NotChangedSignedOut: String(localized: "Du wurdest abgemeldet, bevor die Änderung fertig war. Sie gilt nicht. Melde dich im Menü neu an und versuche es noch einmal.")
        case .RecentLoginRequired: String(localized: "Bestätige zuerst dein Passwort.")
        case .Forbidden: String(localized: "Das ist hier nicht erlaubt.")
        case .NotFound: String(localized: "Das gibt es nicht mehr.")
        case .Conflict: String(localized: "Das ging gerade nicht, weil sich etwas geändert hat oder eine Grenze erreicht ist. Versuche es noch einmal.")
        case .QuotaExceeded: String(localized: "Dein Speicher auf dem Server ist voll. Leere den Papierkorb oder frage den Betreiber nach mehr Platz.")
        case .RateLimited(let seconds, true):
            String(localized: "Der Server braucht dafür noch einen Moment. Warte \(wait(seconds)) und versuche es dann noch einmal.")
        case .RateLimited(let seconds, _):
            String(localized: "Zu viele Versuche. Warte \(wait(seconds)) und versuche es dann noch einmal.")
        case .Server, .InvalidResponse: String(localized: "Der Server hat einen Fehler gemeldet. Versuche es später noch einmal.")
        case .WrongPassword: String(localized: "E-Mail-Adresse oder Passwort stimmen nicht.")
        case .WrongRecoveryKey: String(localized: "Diese Wörter passen nicht zu diesem Konto. Prüfe die Reihenfolge und jedes Wort.")
        case .WrongCode: invalid("code")
        case .WrongInvite: invalid("invite")
        case .TvCodeMismatch: String(localized: "Diese Prüfzahl gehört nicht zu diesem Fernseher. Lade die Seite auf dem Fernseher neu und versuche es noch einmal.")
        case .InvalidInput(let field): invalid(field)
        case .Decrypt: String(localized: "Diese Daten passen nicht zu deinem Schlüssel. Aus Sicherheitsgründen geht es hier nicht weiter.")
        case .NewerVersion: String(localized: "Dafür brauchst du eine neuere Version der App.")
        case .LocationNotRemoved(let count): String(localized: "\(Int(count)) Dateien könnten noch einen Ort verraten und kommen deshalb nicht in ein geteiltes Album. In deiner Sicherung bleiben sie.")
        case .IdentityChanged: String(localized: "Der Schlüssel dieser Person hat sich geändert. Vergleiche den Sicherheitscode neu, bevor du etwas teilst.")
        case .NotVerified: String(localized: "Vergleiche zuerst den Sicherheitscode dieser Person.")
        case .UnexpectedMembers: String(localized: "Der Server nennt in diesem Album Personen, die du nicht hinzugefügt hast. Es wird nichts geteilt. Frage den Betreiber, bevor du weitermachst.")
        case .AlbumOnHold: String(localized: "Dieses Album nimmt gerade nichts Neues an. Öffne es, dort steht der Grund.")
        case .AlbumFull: String(localized: "In diesem Album ist kein Platz mehr. Die Fotos bleiben in deiner Sicherung. Es geht weiter, wenn andere aus dem Album herausgenommen wurden.")
        case .AlreadyClaimed: String(localized: "Ablehnen hilft nicht mehr, die Person hat den Recovery Key schon. Erstelle einen neuen, dann gilt der alte nicht mehr.")
        case .File: String(localized: "Eine Datei konnte nicht gelesen oder geschrieben werden. Prüfe den freien Speicher dieses Geräts.")
        case .DatabaseDamaged: String(localized: "Die gespeicherte Fotoliste ist beschädigt. Melde dich neu an, dann wird sie neu geladen.")
        case .Closed: String(localized: "Abgebrochen.")
        case .Database: String(localized: "Die App konnte ihre Daten auf diesem Gerät nicht lesen oder schreiben. Prüfe den freien Speicher.")
        default: String(localized: "Das hat nicht geklappt. Versuche es noch einmal.")
        }
    }

    private static func wait(_ seconds: UInt64) -> String {
        Duration.seconds(Int(clamping: max(seconds, 1))).formatted(.units(allowed: [.minutes, .seconds], width: .wide, maximumUnitCount: 1, fractionalPart: .hide(rounded: .up)))
    }

    private static func invalid(_ field: String) -> String {
        switch field {
        case "server_url", "url": String(localized: "Diese Serveradresse stimmt nicht.")
        case "email": String(localized: "Diese E-Mail-Adresse stimmt nicht.")
        case "code": String(localized: "Dieser Code stimmt nicht oder ist abgelaufen.")
        case "invite": String(localized: "Diese Einladung gilt nicht oder wurde schon benutzt.")
        case "password", "new_password": String(localized: "Das Passwort braucht mindestens 10 Zeichen.")
        case "account_id": String(localized: "Diese Kontonummer stimmt nicht.")
        case "session": String(localized: "Die gespeicherte Anmeldung ist beschädigt. Melde dich neu an.")
        case "words", "recovery_words": String(localized: "Das sind keine gültigen 24 Wörter. Prüfe, ob eines fehlt oder falsch geschrieben ist.")
        default: String(localized: "Eine Angabe stimmt nicht. Prüfe deine Eingabe.")
        }
    }
}
