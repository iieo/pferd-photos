import AuthenticationServices
import PhotoClient
import UIKit

/// Shows the dialogs of the system for passkeys and for the sign-in page of an organization.
final class SignInDialogs: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding, ASWebAuthenticationPresentationContextProviding {
    static let shared = SignInDialogs()

    /// Passkeys belong to one domain that is fixed when the app is built.
    static func canUsePasskeys(with server: String) -> Bool {
        guard let domain = Bundle.main.object(forInfoDictionaryKey: "AppPasskeyDomain") as? String, !domain.isEmpty,
              let host = URL(string: server)?.host()?.lowercased() else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    struct Unavailable: LocalizedError {
        var errorDescription: String? {
            String(localized: "Dieses Konto ist mit einem Passkey geschützt, den die App bei diesem Server nicht benutzen kann. Melde dich im Browser an und entferne dort den Passkey, oder nimm „Passwort vergessen“ mit deinem Recovery Key.")
        }
    }

    private var continuation: CheckedContinuation<ASAuthorization, any Error>?

    func answer(_ request: PasskeyRequest, server: String) async throws -> String {
        guard Self.canUsePasskeys(with: server) else { throw Unavailable() }
        let result = try await perform(try PasskeyJSON.signInRequest(request.optionsJson))
        guard let credential = result.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else { throw ClientError.InvalidResponse(detail: "passkey") }
        return try PasskeyJSON.answer(credential)
    }

    func create(_ request: PasskeyRequest, server: String) async throws -> String {
        guard Self.canUsePasskeys(with: server) else { throw Unavailable() }
        let result = try await perform(try PasskeyJSON.creationRequest(request.optionsJson))
        guard let credential = result.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else { throw ClientError.InvalidResponse(detail: "passkey") }
        return try PasskeyJSON.answer(credential)
    }

    private func perform(_ request: ASAuthorizationRequest) async throws -> ASAuthorization {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation?.resume(throwing: CancellationError())
            self.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()
        }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        continuation?.resume(returning: authorization)
        continuation = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        continuation?.resume(throwing: (error as? ASAuthorizationError)?.code == .canceled ? CancellationError() : error)
        continuation = nil
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    private var window: UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first.map(UIWindow.init(windowScene:)) ?? UIWindow()
    }

    // MARK: Organization

    private var webSession: ASWebAuthenticationSession?

    /// Returns the one-time code from the address the server sends the browser back to.
    func organizationCode(_ url: String) async throws -> String {
        guard let start = URL(string: url), let scheme = Bundle.main.object(forInfoDictionaryKey: "AppLinkScheme") as? String, !scheme.isEmpty else { throw ClientError.InvalidResponse(detail: "sso") }
        let answer: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: start, callback: .customScheme(scheme)) { url, error in
                if let url { continuation.resume(returning: url) } else {
                    let isCancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    continuation.resume(throwing: isCancelled ? CancellationError() : error ?? CancellationError())
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            webSession = session
            session.start()
        }
        webSession = nil
        guard let code = URLComponents(url: answer, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else { throw ClientError.InvalidResponse(detail: "sso") }
        return code
    }
}

/// WebAuthn as JSON on one side and the types of AuthenticationServices on the other.
nonisolated enum PasskeyJSON {
    private struct Options: Decodable {
        struct PublicKey: Decodable {
            struct Party: Decodable { let id: String? }
            struct User: Decodable { let id: String; let name: String }
            struct Credential: Decodable { let id: String }
            struct Selection: Decodable { let userVerification: String? }
            let challenge: String
            let rpId: String?
            let rp: Party?
            let user: User?
            let allowCredentials: [Credential]?
            let excludeCredentials: [Credential]?
            let userVerification: String?
            let authenticatorSelection: Selection?
        }
        let publicKey: PublicKey
    }

    private static func options(_ json: String) throws -> Options.PublicKey { try JSONDecoder().decode(Options.self, from: Data(json.utf8)).publicKey }

    static func signInRequest(_ json: String) throws -> ASAuthorizationPlatformPublicKeyCredentialAssertionRequest {
        let options = try options(json)
        guard let domain = options.rpId, let challenge = Data(base64URL: options.challenge) else { throw ClientError.InvalidResponse(detail: "passkey") }
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: domain).createCredentialAssertionRequest(challenge: challenge)
        request.allowedCredentials = (options.allowCredentials ?? []).compactMap { Data(base64URL: $0.id) }.map(ASAuthorizationPlatformPublicKeyCredentialDescriptor.init(credentialID:))
        if let verification = options.userVerification { request.userVerificationPreference = .init(rawValue: verification) }
        return request
    }

    static func creationRequest(_ json: String) throws -> ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest {
        let options = try options(json)
        guard let domain = options.rp?.id, let challenge = Data(base64URL: options.challenge), let user = options.user, let userID = Data(base64URL: user.id) else { throw ClientError.InvalidResponse(detail: "passkey") }
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: domain).createCredentialRegistrationRequest(challenge: challenge, name: user.name, userID: userID)
        request.excludedCredentials = (options.excludeCredentials ?? []).compactMap { Data(base64URL: $0.id) }.map(ASAuthorizationPlatformPublicKeyCredentialDescriptor.init(credentialID:))
        if let verification = options.authenticatorSelection?.userVerification { request.userVerificationPreference = .init(rawValue: verification) }
        return request
    }

    static func answer(_ credential: ASAuthorizationPlatformPublicKeyCredentialAssertion) throws -> String {
        try assertion(id: credential.credentialID, client: credential.rawClientDataJSON, authenticator: credential.rawAuthenticatorData, signature: credential.signature, user: credential.userID)
    }

    static func answer(_ credential: ASAuthorizationPlatformPublicKeyCredentialRegistration) throws -> String {
        guard let attestation = credential.rawAttestationObject else { throw ClientError.InvalidResponse(detail: "passkey") }
        return try registration(id: credential.credentialID, client: credential.rawClientDataJSON, attestation: attestation)
    }

    static func assertion(id: Data, client: Data, authenticator: Data, signature: Data, user: Data) throws -> String {
        try credential(id, [
            "clientDataJSON": client.base64URL, "authenticatorData": authenticator.base64URL,
            "signature": signature.base64URL, "userHandle": user.base64URL,
        ])
    }

    static func registration(id: Data, client: Data, attestation: Data) throws -> String {
        try credential(id, ["clientDataJSON": client.base64URL, "attestationObject": attestation.base64URL])
    }

    private static func credential(_ id: Data, _ response: [String: String]) throws -> String {
        let object: [String: Any] = ["id": id.base64URL, "rawId": id.base64URL, "type": "public-key", "response": response, "extensions": [String: String]()]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    }
}

nonisolated extension Data {
    init?(base64URL text: String) {
        var text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        self.init(base64Encoded: text)
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
