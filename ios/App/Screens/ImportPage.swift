import SwiftUI

/// Takes photos over from somewhere else, and says at the end what did not work.
struct ImportPage: View {
    @State private var run = ImportRun.shared
    @State private var choosesFiles = false
    @State private var goesToBackup = false
    @State private var asksToEnd = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch run.phase {
            case .idle: start
            case .scanning: scanning
            case .ready: summary
            case .running, .sending: running
            case .paused(let problem): paused(problem)
            case .finished: report
            }
        }
        .font(.brand(16))
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .fileImporter(isPresented: $choosesFiles, allowedContentTypes: [.folder, .zip], allowsMultipleSelection: true) { result in
            if let urls = try? result.get(), !urls.isEmpty { run.choose(urls) }
        }
        .alert("Import beenden?", isPresented: $asksToEnd) {
            Button("Beenden", role: .destructive) { run.finish() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Was schon übernommen ist, bleibt. Der Rest wird nicht mehr geholt.")
        }
    }

    private var start: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Aus Google Fotos (Takeout), aus Ente Photos oder aus einem Ordner mit Bildern. Datum, Alben und Favoriten kommen mit, wenn sie im Export stehen.")
                .foregroundStyle(Theme.muted)
            Text("Mehrere ZIP-Dateien eines Exports wähle bitte zusammen aus.").foregroundStyle(Theme.muted)
            chooseButton
        }
        .font(.brand(16))
    }

    private var chooseButton: some View {
        Button { choosesFiles = true } label: { Text("Ordner oder ZIP wählen").frame(maxWidth: .infinity) }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("choose-import")
    }

    private var scanning: some View {
        VStack(alignment: .leading, spacing: 8) {
            surface {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(run.found == 0 ? "Wird durchgesehen" : "\(run.found) Dateien gefunden").monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
            quiet("Abbrechen") { run.pause() }
        }
    }

    // MARK: Before

    @ViewBuilder
    private var summary: some View {
        if let scan = run.scan {
            surface {
                Text("\(scan.items.count) Fotos und Videos").font(.brand(20, .semibold, relativeTo: .title3)).accessibilityIdentifier("import-count")
                Text(details(scan)).foregroundStyle(Theme.muted)
                if !scan.trashed.isEmpty { Text("\(scan.trashed.count) Dateien lagen dort im Papierkorb und bleiben draußen.").foregroundStyle(Theme.muted) }
            }
            RowGroup { names("\(scan.unreadable.count) Dateien ließen sich nicht lesen", scan.unreadable) }.padding(.horizontal, -16)
            if ImportRun.canUseBackup {
                Picker("Wohin?", selection: $goesToBackup) {
                    Text("Auf dieses Gerät").tag(false)
                    Text("In die Sicherung").tag(true)
                }
                .pickerStyleForChoices()
                Text(goesToBackup ? "Die Fotos belegen hier keinen Platz. Beschreibungen kommen mit." : "Die Fotos kommen in die Mediathek dieses Geräts. Die Sicherung nimmt sie danach wie alle anderen.").foregroundStyle(Theme.muted)
            }
            if isTooBig(scan) {
                Label("So viel Platz ist auf diesem Gerät nicht frei.", systemImage: "exclamationmark.circle").foregroundStyle(Theme.danger)
            }
            Button { run.begin(goesToBackup ? .backup : .library) } label: { Text("Importieren").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(scan.items.isEmpty || isTooBig(scan))
                .accessibilityIdentifier("start-import")
            quiet("Andere Dateien wählen") { run.finish() }
        }
    }

    private func isTooBig(_ scan: ImportScan) -> Bool { !goesToBackup && !BackupFiles.hasRoom(for: scan.bytes) }

    private func details(_ scan: ImportScan) -> String {
        let size = Int64(clamping: scan.bytes).formatted(.byteCount(style: .file))
        return scan.albums.isEmpty ? size : String(localized: "\(scan.albums.count) Alben, \(size)")
    }

    // MARK: During

    private var running: some View {
        VStack(alignment: .leading, spacing: 12) {
            surface {
                Text("\(run.done) von \(run.total) übernommen").font(.brand(20, .semibold, relativeTo: .title3)).monospacedDigit().accessibilityIdentifier("import-progress")
                ProgressView(value: Double(run.done), total: Double(max(1, run.total))).tint(Theme.ink).padding(.vertical, 6).accessibilityHidden(true)
                Text(run.isWaiting ? "Wartet auf die Sicherung. Im Menü oben steht, woran es liegt." : run.phase == .sending ? "Die letzten Dateien werden gesendet." : "Lass die App dabei offen. Unterbrochen geht es später an derselben Stelle weiter.").foregroundStyle(Theme.muted)
            }
            quiet("Anhalten") { run.pause() }
        }
        .font(.brand(16))
    }

    @ViewBuilder
    private func paused(_ problem: ImportRun.Problem?) -> some View {
        surface {
            Text(run.canResume ? "Import angehalten" : "Das hat nicht geklappt").font(.brand(20, .semibold, relativeTo: .title3))
            Text(problem.map(text) ?? String(localized: "Es geht an derselben Stelle weiter. Nichts kommt doppelt.")).foregroundStyle(Theme.muted)
        }
        if run.canResume {
            Button { run.resume() } label: { Text("Fortsetzen").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("resume-import")
            quiet("Import beenden") { asksToEnd = true }
        } else {
            chooseButton
        }
    }

    private func text(_ problem: ImportRun.Problem) -> String {
        switch problem {
        case .nothingFound: String(localized: "Darin sind keine Fotos oder Videos.")
        case .tooMany: String(localized: "Das sind mehr als 300.000 Dateien. Wähle bitte einen Teil davon.")
        case .sourceMissing: String(localized: "Der Ordner oder die ZIP-Datei ist nicht mehr da oder lässt sich nicht öffnen.")
        case .deviceFull: String(localized: "Auf diesem Gerät ist zu wenig Platz. Schaffe Platz und setze den Import dann fort.")
        case .noAccess: String(localized: "Die App darf keine Fotos hinzufügen. Erlaube es in den Einstellungen unter „Fotos“.")
        case .signedOut: String(localized: "Die Sicherung ist aus oder abgemeldet. Schalte sie ein und setze den Import dann fort.")
        case .other(let text): text
        }
    }

    // MARK: Afterwards

    @ViewBuilder
    private var report: some View {
        let entries = run.log.map { Array($0.entries.values) } ?? []
        let added = entries.count { $0.outcome == .added || $0.outcome == .joined }
        let existing = entries.count { $0.outcome == .existing }
        surface {
            Label(added == 0 ? "Nichts Neues übernommen" : "\(added) Fotos und Videos übernommen", systemImage: "checkmark.circle").font(.brand(20, .semibold, relativeTo: .title3)).accessibilityIdentifier("import-report")
            if existing > 0 { Text("\(existing) waren schon da.").foregroundStyle(Theme.muted) }
        }
        RowGroup { problems(entries, run.scan) }.padding(.horizontal, -16)
        Button { run.finish() } label: { Text("Fertig").frame(maxWidth: .infinity) }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("finish-import")
    }

    @ViewBuilder
    private func problems(_ entries: [ImportEntry], _ scan: ImportScan?) -> some View {
        let lost = entries.filter { !$0.isIn }
        names("\(lost.count { $0.outcome == .unreadable }) Dateien sind beschädigt", lost.filter { $0.outcome == .unreadable }.map(\.name))
        names("\(lost.count { $0.outcome == .unsupported }) Dateien kann dieses Gerät nicht lesen", lost.filter { $0.outcome == .unsupported }.map(\.name))
        names("\(lost.count { $0.outcome == .refused }) Dateien hat die Sicherung abgelehnt", lost.filter { $0.outcome == .refused }.map(\.name))
        names("\(scan?.unreadable.count ?? 0) Dateien ließen sich nicht lesen", scan?.unreadable ?? [])
        names("\(scan?.others.count ?? 0) Dateien sind weder Foto noch Video", scan?.others ?? [])
        names("\(scan?.trashed.count ?? 0) Dateien lagen im Papierkorb", scan?.trashed ?? [])
        let captions = entries.filter { $0.isIn && $0.hasLostCaption == true }.map(\.name)
        names("\(captions.count) Beschreibungen kamen nicht mit, die Mediathek nimmt sie nicht an", captions)
        let undated = entries.filter { $0.isIn && $0.hasNoDate == true }.map(\.name)
        names("\(undated.count) Fotos haben kein Aufnahmedatum", undated)
    }

    /// A line that opens to the names of the files.
    @ViewBuilder
    private func names(_ title: LocalizedStringKey, _ names: [String]) -> some View {
        if !names.isEmpty {
            DisclosureGroup {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(names.sorted().prefix(1000).enumerated()), id: \.offset) { Text($0.element).font(.brand(14, relativeTo: .footnote)).textSelection(.enabled) }
                    if names.count > 1000 { Text("und \(names.count - 1000) weitere").font(.brand(14, relativeTo: .footnote)) }
                }
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            } label: {
                Text(title).font(.brand(16, .medium)).multilineTextAlignment(.leading).frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 3)
        }
    }

    private func surface(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Theme.pale, in: .rect(cornerRadius: 16))
    }

    private func quiet(_ title: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(.brand(16, .semibold)).frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect) }.buttonStyle(.plain)
    }
}
