@preconcurrency import AVFoundation
import CoreImage.CIFilterBuiltins
import PhotoClient
import SwiftUI

/// Both people see the same number. If it is equal on both phones, nobody has put another key in between.
struct SafetyCodeView: View {
    let personID: String
    /// Going on without comparing, only offered for somebody new.
    var skip: (() async throws -> Void)?
    /// After the numbers were found to be equal.
    var done: () async throws -> Void = {}
    @Environment(Account.self) private var account
    @State private var contact: Contact?
    @State private var errorMessage: String?
    @State private var isScanning = false
    @State private var isDifferent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let errorMessage { FormError(text: errorMessage) }
            if let contact { content(contact) } else if errorMessage == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 120) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .task { await load() }
        .fullScreenCover(isPresented: $isScanning) {
            if let contact { CodeScanner(title: "QR-Code auf dem anderen Gerät scannen") { compare($0, contact) } }
        }
    }

    @ViewBuilder
    private func content(_ contact: Contact) -> some View {
        switch contact.trust {
        case .verified: Label("Verglichen", systemImage: "checkmark.circle").font(.brand(17, .semibold)).accessibilityIdentifier("code-verified")
        case .changed:
            Label("Der Schlüssel hat sich geändert", systemImage: "exclamationmark.triangle").font(.brand(17, .semibold))
            Hint("Das passiert, wenn \(account.fullName(of: personID, contact.email)) ein neues Konto hat. Es kann aber auch jemand mitlesen wollen. Bis ihr verglichen habt, wird nichts Neues geteilt.")
        case .unverified: EmptyView()
        }
        Hint("Vergleiche diese Zahlen mit \(account.fullName(of: personID, contact.email)), am besten nebeneinander oder am Telefon. Sind sie gleich, hat niemand die Schlüssel vertauscht.")
        VStack(spacing: 14) {
            if let code = Self.picture(of: contact.safetyCode) {
                Image(uiImage: code).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 170).padding(10).background(.white, in: .rect(cornerRadius: 12)).accessibilityHidden(true)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(Array(contact.safetyCode.split(separator: " ").enumerated()), id: \.offset) { Text($1).font(.brand(18, .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: contact.safetyCode))
            .accessibilityIdentifier("safety-code")
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Theme.pale, in: .rect(cornerRadius: 16))
        Hint("Auf dem anderen Gerät steht der Code im Menü unter „Kontakte“.")
        if isDifferent {
            FormError(text: String(localized: "Teile nichts mit diesem Konto. Entweder ist es das falsche, oder jemand will mitlesen. Prüft die Adresse und fragt den Betreiber."))
        } else if contact.trust != .verified {
            if CodeScanner.isAvailable {
                Button { isScanning = true } label: { Text("QR-Code scannen").frame(maxWidth: .infinity) }.buttonStyle(PrimaryButtonStyle())
            }
            WorkButton(title: "Die Zahlen sind gleich", id: "code-equal") { try await verify(contact) }
            TextButton(title: "Sie sind verschieden", id: "code-different") { isDifferent = true }
            if let skip, contact.trust == .unverified {
                Line()
                Hint("Du kannst auch später vergleichen. Bis dahin vertraust du darauf, dass der Server das richtige Konto nennt.")
                WorkTextButton(title: "Ohne Vergleich weiter", id: "code-skip", work: skip)
            }
        }
    }

    private func load() async {
        do { contact = try await account.signedIn().contact(accountId: personID) } catch { errorMessage = ErrorText.text(error) }
    }

    private func verify(_ contact: Contact) async throws {
        do { try await account.verify(contact.accountId, contact.safetyCode) } catch {
            await load()
            throw error
        }
        await load()
        try await done()
    }

    private func compare(_ text: String, _ contact: Contact) {
        guard text.filter(\.isNumber) == contact.safetyCode.filter(\.isNumber) else { return isDifferent = true }
        Task { do { try await verify(contact) } catch { errorMessage = ErrorText.text(error) } }
    }

    private static func picture(of code: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.filter(\.isNumber).utf8)
        guard let image = filter.outputImage, let picture = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: picture)
    }
}

/// A quiet button that shows a failure and works only once at a time.
struct WorkTextButton: View {
    let title: LocalizedStringKey
    var role: ButtonRole?
    let id: String
    let work: () async throws -> Void
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let errorMessage { FormError(text: errorMessage) }
            TextButton(title: isWorking ? "Bitte warten" : title, role: role, id: id) {
                isWorking = true
                errorMessage = nil
                Task {
                    defer { isWorking = false }
                    do { try await work() } catch is CancellationError {} catch {
                        errorMessage = ErrorText.text(error)
                        AccessibilityNotification.Announcement(ErrorText.text(error)).post()
                    }
                }
            }
            .disabled(isWorking)
        }
    }
}

/// Reads one QR code with the camera and closes.
struct CodeScanner: View {
    let title: LocalizedStringKey
    let found: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var isAllowed: Bool?

    static var isAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.brand(17, .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                IconButton(icon: "xmark", label: "Schließen") { dismiss() }
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(minHeight: 60)
            switch isAllowed {
            case true?:
                Camera { text in
                    dismiss()
                    found(text)
                }
                .ignoresSafeArea(edges: .bottom)
            case false?:
                VStack(alignment: .leading, spacing: 16) {
                    Hint("Die App darf die Kamera nicht benutzen. Erlaube es in den Einstellungen oder tippe den Code ab.")
                    Button("Einstellungen öffnen") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }.buttonStyle(PrimaryButtonStyle())
                }
                .padding(24)
                Spacer()
            case nil: Spacer()
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .foregroundStyle(Theme.ink)
        .task { isAllowed = await AVCaptureDevice.requestAccess(for: .video) }
    }

    private struct Camera: UIViewRepresentable {
        let found: (String) -> Void

        func makeUIView(context: Context) -> Preview { Preview(found) }
        func updateUIView(_ view: Preview, context: Context) {}
        static func dismantleUIView(_ view: Preview, coordinator: ()) { view.stop() }
    }

    private final class Preview: UIView, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "camera")
        private var found: ((String) -> Void)?
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        init(_ found: @escaping (String) -> Void) {
            self.found = found
            super.init(frame: .zero)
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            (layer as? AVCaptureVideoPreviewLayer)?.session = session
            (layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
            queue.async { [session] in session.startRunning() }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used") }

        func stop() { queue.async { [session] in session.stopRunning() } }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else { return }
            MainActor.assumeIsolated {
                found?(text)
                found = nil
            }
        }
    }
}
