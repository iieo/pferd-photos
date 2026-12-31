import CoreGraphics
import CoreImage
import Foundation
import Photos
import Testing
@testable import PhotosApp

/// All names and numbers are made up.
struct SearchTopicTests {
    /// Only from the text, which is enough when it is sure.
    @Test(arguments: [
        ("REWE Markt GmbH\nEUR\nBROT 2,49 A\nMILCH 1,19 A\nSUMME EUR 3,68\nGeg. Girocard 3,68\nMwSt 7% 0,24", SearchTopic.receipts),
        ("Rechnung Nr. 4711\nNetto 100,00 €\nMwSt. 19 % 19,00 €\nGesamtbetrag 119,00 €", .receipts),
        ("STORE #12\nMILK 2.99\nBREAD 3.49\nSUBTOTAL 6.48\nSALES TAX 0.52\nTOTAL 7.00\nCASH 10.00\nCHANGE 3.00", .receipts),
        ("BUNDESREPUBLIK DEUTSCHLAND PERSONALAUSWEIS IDENTITY CARD MUSTERMANN ERIKA Geburtsdatum 12.08.1983 Gültig bis 02.08.2031", .cards),
        ("IDD<<T220001293<<<<<<<<<<<<<<< 6408125<2010315D<<<<<<<<<<<<<4 MUSTERMANN<<ERIKA<<<<<<<<<<<<<", .cards),
        ("DRIVER LICENSE\nDOB Date of birth 01/02/1990\nSex F Height 5-06\nEXPIRY 2030", .cards),
        ("VISA DEBIT 4111 1111 1111 1111 VALID THRU 09/29 ERIKA MUSTERMANN", .cards),
        ("BOARDING PASS MUSTERMANN/ERIKA MUC BER Flight XY 123 Gate G12 Seat 14A", .tickets),
        ("Online-Ticket\nSparpreis\nHinfahrt München Hbf Wagen 7 Sitzplatz 45\nAuftragsnummer ABC123", .tickets),
        ("ADMIT ONE\nGeneral Admission\nDoors 7 PM\nSection B Row 4 Seat 12", .tickets),
        ("Sehr geehrte Frau Muster,\nhiermit bestätigen wir Ihren Antrag. Aktenzeichen 12-34\nMit freundlichen Grüßen\nLandratsamt", .documents),
        ("Geburtsurkunde\nStandesamt Musterstadt\nBescheinigung über die Geburt", .documents),
        ("CERTIFICATE\nThis is to certify that Jane Doe\nhereby certify, signature", .documents),
        ("FRITZ!Box 7590\nWLAN-Name (SSID) Muster\nWLAN-Netzwerkschlüssel 1234 5678 9012", .wifi),
        ("Free Wi-Fi for our guests\nNetwork: Cafe\nPassword: coffee", .wifi),
        ("Ibuprofen 400 mg Filmtabletten\nWirkstoff: Ibuprofen\nZum Einnehmen", .medicine),
        ("Rx only Amoxicillin 500 mg capsules\nPrescription refills 2", .medicine),
    ]) func sureText(text: String, topic: SearchTopic) {
        #expect(TopicRules.written(text)[topic] == 2, "\(text)")
        #expect(topics(PhotoNote(id: "a", text: text)).contains(topic))
    }

    /// Words of a topic can stand anywhere, then nothing is found.
    @Test(arguments: [
        "Willkommen am Königssee\nBitte auf den Wegen bleiben", "Hauptstraße", "STOP", "",
        "Kommst du morgen? Ich bringe die Karten mit und das Passwort sage ich dir dann", "Speisekarte\nSchnitzel 14,90\nPommes 4,50\nCola 3,20",
        "Total schön hier!", "The total number of visitors was 1200 in 2019", "Open daily 9:00 to 18:00", "Freies WLAN", "Hier gilt das Ticket nicht",
        "git merge\n<<<<<<< HEAD\nlet a = 1\n=======", "if (a << 2) { return b }", "Kein Zutritt ohne Ausweis", "Apotheke", "Gate 7", "1234 5678 9012 3456",
        "Tel. 089 1234567", "Dr. Muster\nTermine nach Vereinbarung\nTel. 089 1234567\ninfo@example.org",
    ]) func ordinaryText(text: String) {
        #expect(topics(PhotoNote(id: "a", text: text)).isEmpty, "\(text)")
    }

    @Test func aMotifAloneIsNotEnough() {
        #expect(topics(PhotoNote(id: "a", motifs: ["document", "handwriting", "ticket", "passport"])).isEmpty)
        #expect(topics(PhotoNote(id: "a", motifs: ["mountain", "sky"], text: "Gipfel 2962 m")).isEmpty)
        #expect(topics(PhotoNote(id: "a", motifs: ["passport"], text: "REPUBLIC OF UTOPIA PASSPORT")) == [.cards])
        #expect(topics(PhotoNote(id: "a", motifs: ["handwriting"]), [.notes: 1]) == [.notes])
        #expect(topics(PhotoNote(id: "a"), [.receipts: 2, .documents: 1]) == [.receipts])
        // Name, number and address are on every flyer, only together with the look they are a business card.
        #expect(topics(PhotoNote(id: "a", text: "Erika Muster\nTel. 089 1234567\ninfo@example.org"), [.contacts: 1]) == [.contacts])
    }

    @Test func codes() {
        #expect(topics(PhotoNote(id: "a", hasCode: true)) == [.codes])
        #expect(topics(PhotoNote(id: "a", hasCode: false), [.codes: 2]).isEmpty)
        // From before anybody looked for codes.
        #expect(topics(PhotoNote(id: "a"), [.codes: 2]) == [.codes])
    }

    @Test func seesACode() throws {
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data("example".utf8)]))
        let code = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let image = code.composited(over: CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -80, dy: -80)))
        #expect(PhotoAnalyzer.hasCode(in: try #require(CIContext().createCGImage(image, from: image.extent))))
        #expect(!PhotoAnalyzer.hasCode(in: try #require(CIContext().createCGImage(CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200)), from: CGRect(x: 0, y: 0, width: 200, height: 200)))))
    }

    @Test func accountsHaveCheckDigits() {
        #expect(TopicRules.isAccount("DE89 3704 0044 0532 0130 00"))
        #expect(!TopicRules.isAccount("DE88 3704 0044 0532 0130 00"))
        #expect(!TopicRules.isAccount("DE89"))
    }

    @Test func meaningNeedsALead() {
        let texts = TopicMeaning.texts
        func points(_ scores: [String: Float]) -> TopicRules.Points { TopicMeaning.points(texts.map { scores[$0.text] ?? 0 }) }
        #expect(points([:]).isEmpty)
        #expect(points(["a photo of a store receipt": 0.15]) == [.receipts: 2])
        #expect(points(["a photo of a store receipt": 0.15, "a restaurant menu": 0.14]) == [.receipts: 1])
        #expect(points(["a photo of a store receipt": 0.15, "a restaurant menu": 0.16]).isEmpty)
        #expect(points(["a photo of a store receipt": 0.08]).isEmpty)
        #expect(points(["a photo of a store receipt": 0.18, "a boarding pass": 0.13]) == [.receipts: 2])
    }

    @Test func rowsAreComparedWithEveryText() {
        func meaning(_ parts: [Int: Float]) -> [Float] { (0..<Meaning.width).map { parts[$0] ?? 0 } }
        var rows = MeaningRows(), found: [UInt32: [Float]] = [:]
        for key in 0..<1500 { rows.append(UInt32(key), meaning(key == 1200 ? [0: 0.6, 1: 0.8] : [2: 1])) }
        rows.compare(with: [meaning([0: 1]), meaning([1: 1])]) { found[$0] = Array($1) }
        #expect(found.count == 1500)
        #expect(zip(found[1200] ?? [], [0.6, 0.8]).allSatisfy { abs($0 - $1) < 0.01 } && found[1200]?.count == 2)
        #expect(found[3] == [0, 0])
    }

    /// Notes from before there were topics.
    @Test func oldNotesCanBeRead() throws {
        let old = Data(#"[{"id":"a","motifs":["dog"],"isAlone":false,"isBest":false,"isRemoved":false}]"#.utf8)
        let notes = try JSONDecoder().decode([PhotoNote].self, from: old)
        #expect(notes == [PhotoNote(id: "a", motifs: ["dog"])] && notes[0].hasCode == nil)
    }

    @Test func onlyChangesAreSortedAgain() async {
        let book = NoteBook()
        await book.add([PhotoNote(id: "a"), PhotoNote(id: "b")])
        #expect(Set(await book.takeUnsorted().keys) == ["a", "b"])
        #expect(await book.takeUnsorted().isEmpty)
        var gone = PhotoNote(id: "b")
        gone.isRemoved = true
        await book.add([gone])
        let changes = await book.takeUnsorted()
        #expect(changes.keys.first == "b" && changes["b"] == .some(nil))
    }

    @Test func endingsOfFiles() async {
        let book = NoteBook()
        await book.add([PhotoNote(id: "gif", name: "Katze.GIF"), PhotoNote(id: "raw", name: "IMG_1.dng Am See"), PhotoNote(id: "photo", name: "IMG_2.HEIC gif")])
        #expect(await book.photos(endingIn: ["gif"]) == ["gif"])
        #expect(await book.photos(endingIn: SearchQuery.Kind.raw.endings) == ["raw"])
        #expect(await book.photos(endingIn: []).isEmpty)
    }

    /// Whether iOS answers for every kind, the numbers depend on the library.
    @Test(.enabled(if: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)) func everyKindCanBeAsked() async {
        let counts = await PhotoList.counts(SearchQuery.Kind.media, snapshot: nil, backupOnly: [], locked: [])
        for kind in SearchQuery.Kind.media {
            let list = await PhotoList.load(.search(SearchQuery(kinds: [kind], leavesOutArchive: true)))
            #expect(list.count == counts[kind], "\(kind)")
        }
    }

    private func topics(_ note: PhotoNote, _ meaning: TopicRules.Points = [:]) -> Set<SearchTopic> { TopicRules.topics(TopicRules.points(note), meaning) }
}
