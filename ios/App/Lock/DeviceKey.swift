import LocalAuthentication

/// Face ID, Touch ID or the passcode of the device.
enum DeviceKey {
    enum Failure: LocalizedError {
        case noPasscode, notConfirmed

        var errorDescription: String? {
            switch self {
            case .noPasscode: String(localized: "Auf diesem Gerät ist kein Code eingerichtet. Ohne ihn lässt sich nichts sperren und nichts Gesperrtes öffnen. Du kannst ihn in den iOS-Einstellungen anlegen.")
            case .notConfirmed: String(localized: "Das hat nicht geklappt. Versuche es noch einmal.")
            }
        }
    }

    static var exists: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    /// Returns `false` when the person cancels.
    static func confirm(_ reason: String) async throws -> Bool {
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            throw (problem as? LAError)?.code == .passcodeNotSet ? Failure.noPasscode : Failure.notConfirmed
        }
        do { return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) } catch let error as LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel: return false
            case .passcodeNotSet: throw Failure.noPasscode
            default: throw Failure.notConfirmed
            }
        }
    }
}
