# iPhone-App

SwiftUI, ab iOS 18. Zeigt die Fotos aus der Mediathek des iPhones. Wer möchte, richtet im Menü eine Sicherung auf einem eigenen Server ein. Dann stehen auch die Fotos in der Zeitleiste, die nur noch dort liegen.

## Starten

1. `ios/PhotosApp.xcodeproj` in Xcode öffnen.
2. Oben ein iPhone wählen und auf „Run“ drücken.
3. Für ein echtes iPhone unter „Signing & Capabilities“ das eigene Team auswählen.

`Generated/` erzeugt `scripts/build-ios.sh`, dort nichts von Hand ändern.

Eine Adresse ohne Verschlüsselung nimmt nur der Debug-Build an, und nur `localhost`.

## Eigene Marke

Alles, was eine eigene Fassung ändert, steht in `Config/Brand.xcconfig`. Code muss dafür niemand anfassen.

| Eintrag | Bedeutung |
| --- | --- |
| `APP_DISPLAY_NAME` | Name unter dem Symbol und unter „Über die App“ |
| `APP_BUNDLE_ID` | Eindeutige Kennung, zum Beispiel `org.example.photos`. Das Widget, die Erweiterung zum Sichern (`.share`) und die App Group leiten sich davon ab |
| `APP_COLOR`, `APP_COLOR_DARK` | Farbe der Hauptknöpfe und Schalter, sechs Stellen ohne `#`. Leer bleibt alles schwarzweiß. Ob die Schrift darauf weiß oder schwarz ist, rechnet die App selbst aus. Ist die Farbe für Schalter zu hell, bleiben diese dunkel |
| `APP_ICON` | Name des Symbols in `App/Resources/Assets.xcassets`. Dort ein eigenes App-Symbol mit 1024 mal 1024 Punkten anlegen |
| `APP_SERVER` | Adresse, die beim Einrichten der Sicherung schon dasteht |
| `APP_SOURCE_URL` | Link zum Quellcode. Die AGPL verlangt, dass er zur ausgelieferten Fassung passt |
| `APP_IMPRINT_URL`, `APP_PRIVACY_URL` | Impressum und Datenschutzerklärung. Leere Einträge erscheinen nicht |
| `APP_FACE_MODEL` | `YES` nimmt das Modell für Gesichter in die App auf, siehe „Gesichter“. In Release steht es auf `NO` |
| `APP_MEANING_MODEL` | `YES` nimmt die Modelle für die Suche nach Bedeutung in die App auf, siehe „Suche nach Bedeutung“. Sie machen die App etwa 156 MB größer |
| `APP_LINK_SCHEME`, `APP_PASSKEY_DOMAIN` | Rückkehr aus der Anmeldung über einen anderen Dienst und Domain für Passkeys |

In dieser Datei beginnt mit zwei Schrägstrichen ein Kommentar. Adressen deshalb so schreiben: `https:/$()/example.org/impressum`. Nur `https` wird angezeigt.

## Aufbau

- `App/Library`: Mediathek und Sicherung als eine Liste (`PhotoList`, `PhotoItem`), Teilen ohne Ort (`ShareExport`), eigener Export mit Ort (`LibraryExport`).
- `App/Backup`: `Account` hält die Anmeldung und den letzten Stand vom Server. `BackupPlan` vergleicht, `BackupEngine` sichert, `BackgroundUploads` macht im Hintergrund weiter, `ContinuedBackup` nach einem Tipp auch mit voller Geschwindigkeit, `SavePhotosIntent` ist die Aktion für Kurzbefehle. Was das System zulässt, steht in `docs/hintergrund-upload.md`. `BackupLedger` merkt sich, was von diesem Gerät schon verglichen ist. `FreeSpace` löscht nur, was der Server unmittelbar davor bestätigt hat. `BackupSettings` hält fest, was gesichert wird: alle Fotos oder nur ausgewählte Alben. Ist kein Album gewählt, wird nichts gesichert, und der Status sagt das. Wird ein Album abgewählt, nimmt `BackupEngine` seine wartenden Fotos aus der Warteschlange. Gesichertes bleibt, ebenso alles, was jemand von Hand sichert (`isKept`), und die neue Fassung eines schon gesicherten Fotos.
- `App/Sharing`, `App/Screens/Sharing`: Personen, Links, Eingang für Gäste, Kommentare, Fernseher und Vertrauensperson. `AccountSharing` ruft nur den Client auf, der die Schlüssel prüft. `PeopleNames` legt eigene Namen für Personen in die verschlüsselten Einstellungen (`person-name:` und die Konto-ID). `AutoSharing` nimmt neue Fotos aus gewählten Ordnern oder Zeiträumen in ein Album auf, die Regel gilt nur auf diesem Gerät.
- `App/Edit`: Bearbeiten und Text im Bild. `EditDraw` ist die Zeichenfläche mit Zoom und Pipette, `EditPen` kennt Farben, Stifte und Formen. Formen werden als gewöhnliche Striche gespeichert. `EditRecipe` ist alles, was eingestellt wurde, und liegt als Bearbeitungsdaten am Foto. `EditRender` rechnet immer vom Original aus, für die Vorschau (`EditSmall`) wie für die fertige Datei. `EditSave` legt die neue Fassung neben das Original, in der Mediathek oder als Stapel in der Sicherung. Dort stehen die Einstellungen samt Verweis auf das Original im privaten Teil der Metadaten (`savedEdit`), höchstens 16 KiB. Passt eine große Zeichnung nicht hinein, sagt die App das vor dem Sichern. `EditSwaps` tauscht nach einer Bearbeitung die Datei in allen Alben aus, damit auch Links und Fernseher nur die neue Fassung bekommen. Nicht angeboten werden RAW, Zeitlupe, Kinomodus, räumliche Aufnahmen und GIF.
- `App/Search`: Suche nach Motiv, Text und Ort sowie ähnliche Bilder, alles auf dem Gerät mit Vision. `SearchReader` liest aus einer Eingabe Zeit, Art, Menschen und Orte heraus, deutsch und englisch unabhängig von der Gerätesprache, `SearchLookup` sucht damit. `Tests/SearchSamples.swift` listet Anfragen mit ihrer Deutung. `PhotoIndex` sieht die Fotos schonend durch, `NoteFile` legt die Ergebnisse verschlüsselt ab. Motive erkennt Vision nur auf einem echten iPhone, nicht im Simulator.
- `App/Import`: Google Takeout, Export von Ente Photos und Ordner. `ZipFile` traut keiner Angabe im Archiv, `ImportScan` ordnet die JSON-Dateien zu, `ImportRun` übernimmt eins nach dem anderen und merkt sich jedes Ergebnis.
- `App/Cleanup`: „Aufräumen“ mit großen Videos, unscharfen Bildern und alten Bildschirmfotos. `FileSize` nennt nur Größen, die feststehen, `Sharpness` misst Unschärfe im Durchgang von `PhotoIndex` mit. Favoriten und gesperrte Fotos sind nie dabei.
- `App/Details`: Was über ein Foto bekannt ist und das Ausschneiden eines Motivs mit Vision. Dafür wird nie ein Original geladen, und ein Ausschnitt trägt keine Angaben des Fotos.
- `App/Faces`: Gesichter finden, vergleichen und benennen, siehe „Gesichter“.
- `App/Trips`: `TripFinder` erkennt aus Ort und Zeit eine Reise, die gerade zu Ende ging. Gemerkt werden nur die Tage beantworteter Vorschläge, keine Orte.
- `App/Notices`: Mitteilungen, die dieses Gerät nach einem Abgleich selbst erzeugt. Es gibt keinen Push-Dienst, sie kommen also erst, wenn iOS die App nachsehen lässt. `NoticeText` hält Namen heraus, solange sie niemand einschaltet.
- `ShareExtension`: „Sichern“ im Teilen-Menü anderer Apps. Sie kennt weder Konto noch Schlüssel und legt nur Dateien in die App Group (`Shared/ShareBox`). `App/Import/ShareIntake` prüft ihren Inhalt, übernimmt sie beim nächsten Öffnen und löscht sie dort.
- `Widget`, `Shared`: Das Widget liest nur verkleinerte Bilder aus der App Group, die `MemoryPictures` für zwei Wochen ablegt. Ist es ausgeschaltet oder nicht auf dem Home-Bildschirm, liegt dort kein Bild.
- `App/Screens/Backup`: Einrichten, Auswahl der Alben (`BackupScope`), Konto, Recovery Key ansehen und ersetzen, Hinweise zur Kontosicherheit, Status und Speicherplatz.

Die App legt Schlüssel und Token nur im Schlüsselbund ab, ohne Backup und nur für dieses Gerät. Eine Ausnahme gibt es: Laufen Uploads im Hintergrund weiter, bekommt iOS für jeden Teil einen Auftrag, in dem das Sitzungstoken als Header steht, und speichert ihn selbst, bis er fertig ist oder die App ihn beim nächsten Öffnen zurückholt. Schlüssel sind nie darin, die Teile sind vorher verschlüsselt. Als gesichert gilt ein Foto erst, wenn `localFiles()` für alle seine Teile `saved` meldet. Eine Datei ohne lesbares Vorschaubild wird trotzdem gesichert, mit einer grauen Fläche als Vorschau.

## Suche nach Bedeutung

„Kind mit rotem Fahrrad“ und „child on a red bike“ finden dieselben Fotos, auch wenn keins der Wörter irgendwo steht. Dafür macht ein Modell aus Bild und Text vergleichbare Zahlen, alles auf dem Gerät. Die Modelle liegen nicht im Repository. `scripts/meaning-model.sh` lädt sie mit fester Prüfsumme und legt sie verkleinert in `MeaningModel/` ab, das dauert bis zu einer halben Stunde. Fehlen sie, sucht die App wie zuvor nur nach Wörtern.

**Modell:** [SigLIP 2, Base, Patch 16, 224 Pixel](https://huggingface.co/google/siglip2-base-patch16-224) von Google, Gewichte unter Apache 2.0. Die App nennt es unter „Lizenzen“. Trainiert wurde es laut [Paper](https://arxiv.org/abs/2502.14786) mit WebLI, 10 Milliarden Bildern samt Texten aus dem Netz, 90 Prozent davon von englischen Seiten. Google hat diese Sammlung nicht veröffentlicht und sagt nichts zu den Rechten an den einzelnen Bildern.

- `MeaningTokens` zerlegt Text genau wie das Original. Verglichen mit 55728 deutschen und englischen Sätzen, kein Unterschied. Aus dem Wortschatz von 256000 Stücken bleiben die 70148 aus `scripts/meaning-model/words.txt`, gezählt in den Sätzen von Tatoeba. Was fehlt, setzt sich aus kleineren Stücken oder einzelnen Bytes zusammen.
- Text muss klein geschrieben hinein, so wurde trainiert. Groß geschriebenes Deutsch findet sonst fast nichts.
- `MeaningFile` legt je Foto 768 Zahlen zu 8 Bit ab, verschlüsselt mit dem Schlüssel der Notizen. Sie verlassen das Gerät nie und verschwinden, wenn „Inhalte erkennen“ ausgeht. Ein anderes Modell braucht einen neuen Namen in `Meaning.name`, dann werden nur diese Zahlen neu berechnet.
- Von Videos zählen das Vorschaubild und bis zu drei Bilder aus dem Verlauf.

Gemessen an den 3600 Fotos von [Crossmodal-3600](https://google.github.io/crossmodal-3600/) mit je zwei deutschen und englischen Beschreibungen. Für kurze Anfragen wie „Hund“ gilt ein Foto als richtig, wenn die Beschreibung das Wort nennt, 48 Anfragen, Anteil unter den ersten zehn:

| | Beschreibung findet ihr Foto als erstes, unter 5, unter 10 | Kurze Anfragen |
| --- | --- | --- |
| Nur Schlagwörter von Vision, Deutsch | 4, 11, 15 % | 50 % |
| Nur Schlagwörter von Vision, Englisch | 6, 14, 19 % | 52 % |
| Verkleinertes Modell der App, Deutsch | 68, 89, 93 % | 73 % |
| Verkleinertes Modell der App, Englisch | 58, 82, 89 % | 79 % |

Bei derselben kurzen Anfrage in beiden Sprachen stimmen von den ersten zehn Fotos im Mittel sieben überein. Unverkleinert läge Deutsch beim ersten Treffer 1,4 Punkte höher. Bilder und Beschreibungen sind sauberer als eine echte Mediathek, und der Ersteller des Modells kannte diese Sammlung.

`Meaning.least` und `Meaning.share` entscheiden, wann ein Foto als passend gilt. Passt keines, zeigt die Suche die 24 ähnlichsten, denn sie soll immer die besten Bilder liefern. Nur wenn der Name eines Albums oder einer Person passt, bleiben sie weg. Gewählt an der einen Hälfte der Bilder und Anfragen, geprüft an der anderen: Dort lagen von den Anfragen, zu denen es Fotos gibt, 18 Prozent (Deutsch) und 0 Prozent (Englisch) unter der Grenze. Von Anfragen, die in keiner Beschreibung vorkommen, lagen 78 und 52 Prozent darunter, die übrigen zeigten im Mittel sechs bis zehn Fotos. Ganz sicher ist diese Grenze also nicht.

## Medienarten und Wichtiges

Ohne Eingabe zeigt die Suche zwei Listen, jeweils nur mit Zeilen, zu denen es Fotos gibt. Archiviertes und Gesperrtes zählt nicht mit.

**Medienarten** kommen aus `mediaType`, `mediaSubtypes` und den Alben, die iOS selbst führt (`SearchQuery.Kind`). HDR fehlt, denn iOS markiert damit nur alte Aufnahmen und führt kein Album dafür. Von Fotos, die nur in der Sicherung liegen, sind Videos, Live Photos, Serien und Panoramen erkennbar, GIF und RAW an der Endung des Dateinamens. Bei Selfies, Porträts, Langzeitbelichtungen, Zeitraffer, Zeitlupe, Kinomodus, räumlichen Aufnahmen, Bildschirmfotos und Bildschirmaufnahmen weiß die Sicherung davon nichts, sie zählen nur auf dem Gerät.

Auf Android heißt „Live Photos“ später „Bewegungsfotos“. Statt Kinomodus und Langzeitbelichtung gibt es Nachtaufnahmen und 360-Grad-Fotos, sofern der Hersteller sie in der Datei kennzeichnet. Selfies und Bildschirmfotos erkennt Android an Kamera und Ordner.

**Wichtiges** (`SearchTopic`): Dokumente, Belege, Ausweise und Karten, Tickets und Buchungen, Notizen und Tafeln, QR-Codes, Visitenkarten, WLAN-Zugänge, Medikamente. `TopicRules` zählt Hinweise aus Motiven, aus Wörtern und Mustern im Text und aus der Bedeutung. Ein einzelner Hinweis reicht nie, nur ein sicherer. Gespeichert wird davon nur auf diesem Gerät, ob ein QR-Code zu sehen ist (nie sein Inhalt) und wie viele Fotos jede Zeile zuletzt hatte. `TopicSorter` merkt sich das Ergebnis im Speicher und sieht nur neue Fotos an. Ohne das Bedeutungsmodell bleiben Motive und Text, dann fehlt mehr. Visitenkarten gibt es nur mit Modell.

Eingestellt an 968 Bildern (Flickr, TextVQA, COCO, CORD, RVL-CDIP und eigene Beispiele) mit den Modellen von macOS: Alle 30 Kassenbons aus CORD landen unter Belege. Von 319 Landschaften, Tieren, Menschen und Alltagsbildern ohne Dokumente (rund 90 davon doppelt) landet keines irgendwo. Von 386 Alltagsbildern mit Schrift sind es 15, davon sind etwa vier falsch. Geprüft wurde an denselben Bildern, für echte Mediatheken ist das nur ein Anhalt. Für Visitenkarten, WLAN-Zugänge und Medikamente gab es kaum Beispiele, sie sind am wenigsten geprüft.

## Gesichter

Apples Vision findet Gesichter und richtet sie auf. Zum Vergleichen braucht es ein Modell, das nicht im Repository liegt. `scripts/face-model.sh` lädt es mit fester Prüfsumme und legt es umgewandelt in `FaceModel/` ab. Das Skript braucht `uv`. Fehlt das Modell oder steht `APP_FACE_MODEL` auf `NO`, erscheint in der App nirgends etwas über Gesichter.

**Vor einer Veröffentlichung zu klären:** Das Modell SFace steht im OpenCV Zoo unter Apache 2.0. Mit welchen Bildern genau diese Gewichte trainiert wurden, sagt niemand. Das zugehörige Paper nutzt Sammlungen von Webbildern für die Forschung. Deshalb ist es in Release aus.

- `FaceIndex` sieht nach dem Einschalten die eigenen Fotos der Sicherung durch, so schonend wie `PhotoIndex`. Gesperrte Fotos und Fotos anderer aus geteilten Alben bleiben außen vor.
- `FaceSorter` legt Gesichter zusammen, lieber zwei Gruppen für einen Menschen als zwei Menschen in einer. Was jemand entschieden hat, ändert es nie. Ausgelassene Gesichter ohne neue Entscheidung ordnet `FaceTable.sorted()` jedes Mal neu zu, gleich nach der Antwort und nie zurück zu der Person.
- `FaceTable` hält die Merkmale nur im Speicher, solange sie gebraucht werden. Abgelegt sind sie in der verschlüsselten Datenbank des Clients.
- `FacePeople` ist, was die Seiten zeigen, ohne alles aus gesperrten Alben.

Die Grenzen in `FaceSorter.Limits` und `FaceTable` gelten nur für dieses Modell. Gemessen sind sie an 1026 gemeinfreien Fotos der NASA von 76 Menschen: 79 Prozent der Gesichter kamen in Gruppen, keins in eine falsche. Kinder und Geschwister waren kaum dabei. Ein anderes Modell braucht einen neuen Namen in `FaceComparer.name` und neue Grenzen, dann werden alle Fotos neu durchgesehen. Namen und Entscheidungen bleiben.

## Daten von anderen

- `scripts/meaning-model/words.txt`: Stücke aus dem Wortschatz von SigLIP 2, Apache 2.0. Welche davon bleiben, ist an Sätzen von [Tatoeba](https://tatoeba.org) gezählt, die Sätze selbst sind nicht enthalten.
- `Places.tsv`: Ortsnamen aus Natural Earth, gemeinfrei.
- `Motifs.tsv`: Selbst geschriebene deutsche Wörter zu den Motiven von Vision.
- Die Karte kommt von Apple. Die App sagt das vor dem ersten Öffnen und unter „Über die App“.

## Testdaten

`scripts/seed-ios.py` füllt einen laufenden Simulator in etwa zwei Minuten mit rund 150 Aufnahmen. Es braucht [uv](https://docs.astral.sh/uv/), lädt einmal gut 30 MB und legt sie unter `~/Library/Caches/pferd-photos-seed` ab. Es fügt nur hinzu und löscht nie etwas. Laufen mehrere Simulatoren, verlangt es `--device <id>`. Ein echtes iPhone kann es nicht erreichen.

```
scripts/seed-ios.py
scripts/seed-ios.py --only documents,people
```

| Teil | Inhalt |
| --- | --- |
| `places` | Landschaften, Städte und Tiere mit Ort, Zeit und Kamera. Darunter Fotos vom heutigen Tag in früheren Jahren, Juni 2026 und eine Reise vor zwei Wochen |
| `media` | Video, Zeitlupe, Bildschirmaufnahme, Live Photo, Serie, Porträt, HDR, Panorama, GIF, Bildschirmfoto, ein sehr großes und ein unscharfes Bild, eine exakte Kopie |
| `documents` | Gezeichnete Belege, Rechnungen, Brief, Vertrag, Ausweise, Tickets, Visitenkarte, QR-Codes, Notiz, WLAN, Medikationsplan und Rezept, deutsch und englisch. Alles ist erfunden und als Muster beschriftet |
| `people` | 13 Menschen aus vier Crews der NASA, die über gemeinsame Mitglieder zusammenhängen |

Was schon da ist, kommt kein zweites Mal dazu, außer mit `--again`. Zeitraffer und Selfies fehlen, weil iOS sie beim Hinzufügen nicht als solche erkennt.

**Wer mit wem:** Die Karte braucht das Modell für Gesichter, eine Sicherung und Namen. Mit `--name-people` erledigt das ein UI-Test in einem Zug. Er legt am Server auf diesem Rechner ein Konto an, sichert, schaltet Gesichter ein und benennt alle 13. Hat die App schon ein Konto, bleibt es, und die beiden Angaben zum Server können weg.

```
ios/scripts/face-model.sh
scripts/seed-ios.py --name-people --server http://localhost:8080 --server-log /pfad/zum/server.log
```

Den Server dafür starten wie unter „Gegen einen echten Server“. Bricht das Benennen ab, macht derselbe Befehl dort weiter.

Die Fotos der Menschen sind in den USA gemeinfrei, zeigen aber echte Personen. Sie sind nur zum Testen da und gehören nicht ins Repository, nicht in Bildschirmfotos für andere und nicht in Werbung. Adressen und Prüfsummen stehen in `scripts/seed-ios.json`.

## Tests

- `Tests/`: Gruppieren nach Tagen, Zoomstufen, Suche, Entfernen des Aufnahmeorts aus Fotos und Videos, Import samt kaputten und bösartigen ZIP-Dateien. `ImportLibraryTests` legt bei jedem Lauf vier Aufnahmen und ein Album in der Mediathek an.
- `UITests/`: Ein Durchlauf durch die App mit Bildschirmfotos. Der Simulator braucht vorher Fotos, darunter welche vom Juni 2026, und den Zugriff darauf:

```
scripts/seed-ios.py
xcrun simctl privacy booted grant photos app.pferdphotos.ios
```

Der Durchlauf legt Alben an und löscht bei jedem Start ein Foto. Nicht auf einem echten iPhone ausführen. `testAlbumSearch` legt neun Alben mit „Suche“ und vier Ziffern im Namen an und löscht alle Alben mit solchen Namen. Für `testVideo` muss ein Video in der Mediathek liegen, `testLargeLibrary` ist für einen Simulator mit einigen Tausend Bildern gedacht. `testMemories` braucht Fotos vom heutigen Tag aus früheren Jahren, `testWidget` legt das Widget auf den Home-Bildschirm. `testImport` braucht in der App „Dateien“ unter „Auf meinem iPhone“ eine `Takeout-Beispiel.zip`. `testMergeDuplicates` löscht Kopien und läuft nur mit `TEST_RUNNER_BACKUP_DELETE=1`.

`ExtrasWalkthroughTests` zeigt Aufräumen, Reisealbum und Sichern aus Apples Fotos-App. `testTripAlbum` braucht Fotos mit Ort aus mehreren Monaten und von einer Reise in den letzten Wochen, sonst wird er übersprungen, und lässt ein Album zurück. `ShareIntakeTests` legt bei jedem Lauf ein kleines Bild in die Mediathek.

`FaceWalkthroughTests` braucht das Modell, einen echten Server wie unten und einige Fotos derselben Menschen im Simulator.

### Gegen einen echten Server

`BackupServerTests` und `BackupWalkthroughTests` laufen nur, wenn diese Variablen gesetzt sind. Der Server braucht offene Registrierung und darf keinen Mailversand haben, denn die Tests lesen den Code aus seinem Log.

```
export TEST_RUNNER_BACKUP_SERVER=http://localhost:8080
export TEST_RUNNER_BACKUP_LOG=/pfad/zum/server.log
```

- `TEST_RUNNER_BACKUP_VIDEO=/pfad/video.mov`: Abbruch mitten im Hochladen und Fortsetzen. Das Video sollte 1080p haben und mindestens 120 MB groß sein, denn einen Rest unter 64 MB sichert die App im Hintergrund noch selbst zu Ende. Es liegt danach in der Mediathek des Simulators.
- `TEST_RUNNER_BACKUP_SLOW=http://localhost:8091` und `TEST_RUNNER_BACKUP_LONG_VIDEO=/pfad/lang.mp4`: misst Start und Sprünge eines Videos aus der Sicherung. Unter der Adresse muss derselbe Server mit gebremster Leitung antworten, das Video sollte 720p haben und mehrere Minuten dauern. Mit `TEST_RUNNER_BACKUP_VIDEO` prüft er auch den Wechsel vom Original zur kleinen Fassung.
- `TEST_RUNNER_BACKUP_STORAGE=/pfad/zu/PHOTOS_STORAGE`: prüft, dass „Speicherplatz freigeben“ kein Foto anbietet, von dem auch nur ein Teil fehlt. Der Test entfernt dafür Dateien seines eigenen Kontos aus dem Speicher des Servers und braucht ein Live Photo in der Mediathek. Er lässt Alben „Ganz …“ mit Testfotos zurück.
- `TEST_RUNNER_SHARING_FOLDER=/pfad/leerer-ordner`: Links und Fernseher in einem echten Browser. Vorher in einem zweiten Terminal starten (braucht `pnpm install` und ein gebautes `web/dist`):

```
TEST_DATABASE_URL=postgres://…@127.0.0.1/testdatenbank node ios/scripts/test-browser.mjs /pfad/leerer-ordner
```

  Die Datenbank brauchen nur der Test, der die Wartezeit der Vertrauensperson zurückdreht, und der, der die Sitzung beendet. Ein anderer Rechner als dieser wird abgelehnt.
- `testSharingOwner` mit `testSharingGuest` und `testSharingMoreOwner` mit `testSharingMoreGuest` spielen zwei Personen. Beide Tests eines Paares müssen gleichzeitig auf zwei Simulatoren laufen, mit demselben leeren Ordner in `TEST_RUNNER_SHARING_FOLDER`.
- `testBeforeUpdate` und `testAfterUpdate` prüfen, dass eine neue Version die Daten einer älteren weiterführt. Der erste läuft mit der alten App (eine `.xctestrun`-Datei, deren `UITargetAppPath` auf sie zeigt), der zweite danach mit der neuen. Beide brauchen dieselbe Datei in `TEST_RUNNER_UPDATE_NOTE`, der erste legt sie an. Er löscht ein Foto aus der Mediathek des Simulators. Mit `TEST_RUNNER_UPDATE_SIGNED_OUT=1` meldet sich der zweite zuerst neu an. Dafür vorher alle Sitzungen des Kontos am Server beenden.
- `testSignInAgain` beendet mitten in einer Sicherung die Sitzung am Server und meldet sich neu an. Er braucht den Browser-Ordner von oben und einige tausend Fotos.
- `testMainPages` macht Bilder aller Hauptseiten, hell und dunkel. Mit `TEST_RUNNER_ONLY_LIGHT=1` nur hell.
- `LockWalkthroughTests` prüft App-Sperre und gesperrte Alben. Er meldet dem Simulator selbst ein passendes oder fremdes Gesicht, richtet dafür Face ID ein und schaltet am Ende alles wieder aus. `testNothingOfALockedAlbumStays` braucht die Serie und ein Video. `testLockBeforeUpdate` und `testLockAfterUpdate` gehören zum Update-Test: Der erste läuft mit einer App, die `Lock.json` noch unverschlüsselt schrieb, der zweite mit der neuen. Ohne `TEST_RUNNER_UPDATE_NOTE` werden beide übersprungen.
- `LayoutTests` prüft, dass Gehaltenes, Gesuchtes und Geöffnetes an seinem Platz bleibt: Rahmen vorher und nachher.
- `TEST_RUNNER_README_PICTURES=1`: `testReadmePictures` und danach `testReadmeAlbum` machen auf einem iPhone 17 Pro ohne Konto die Bilder für das README. `scripts/readme-pictures.py` setzt sie in einen Geräterahmen. Das dunkle Bild kommt von Hand dazu, mit `xcrun simctl ui booted appearance dark`.
- `scripts/test-all.sh` baut einmal und verteilt fast alle Tests auf zwei Simulatoren. Wie man es aufruft, steht am Anfang der Datei.
- `TEST_RUNNER_BACKUP_DELETE=1`: `testPhotosOnlyInBackup` löscht wirklich **alle** Fotos des Simulators und braucht mindestens ein Video darunter. Danach neu mit `simctl addmedia` füllen.
- `TEST_RUNNER_BACKUP_LARGE=1`: `testLargeBackup` sichert eine große Mediathek und misst Start und Scrollen.
