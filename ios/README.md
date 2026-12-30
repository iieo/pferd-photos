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
| `APP_BUNDLE_ID` | Eindeutige Kennung, zum Beispiel `org.example.photos`. Das Widget und die App Group leiten sich davon ab |
| `APP_COLOR`, `APP_COLOR_DARK` | Farbe der Hauptknöpfe und Schalter, sechs Stellen ohne `#`. Leer bleibt alles schwarzweiß. Ob die Schrift darauf weiß oder schwarz ist, rechnet die App selbst aus. Ist die Farbe für Schalter zu hell, bleiben diese dunkel |
| `APP_ICON` | Name des Symbols in `App/Resources/Assets.xcassets`. Dort ein eigenes App-Symbol mit 1024 mal 1024 Punkten anlegen |
| `APP_SERVER` | Adresse, die beim Einrichten der Sicherung schon dasteht |
| `APP_SOURCE_URL` | Link zum Quellcode. Die AGPL verlangt, dass er zur ausgelieferten Fassung passt |
| `APP_IMPRINT_URL`, `APP_PRIVACY_URL` | Impressum und Datenschutzerklärung. Leere Einträge erscheinen nicht |
| `APP_LINK_SCHEME`, `APP_PASSKEY_DOMAIN` | Rückkehr aus der Anmeldung über einen anderen Dienst und Domain für Passkeys |

In dieser Datei beginnt mit zwei Schrägstrichen ein Kommentar. Adressen deshalb so schreiben: `https:/$()/example.org/impressum`. Nur `https` wird angezeigt.

## Aufbau

- `App/Library`: Mediathek und Sicherung als eine Liste (`PhotoList`, `PhotoItem`), Teilen ohne Ort (`ShareExport`), eigener Export mit Ort (`LibraryExport`).
- `App/Backup`: `Account` hält die Anmeldung und den letzten Stand vom Server. `BackupPlan` vergleicht, `BackupEngine` sichert, `BackgroundUploads` macht im Hintergrund weiter. `BackupLedger` merkt sich, was von diesem Gerät schon verglichen ist. `FreeSpace` löscht nur, was der Server unmittelbar davor bestätigt hat.
- `App/Sharing`, `App/Screens/Sharing`: Personen, Links, Eingang für Gäste, Kommentare, Fernseher und Vertrauensperson. `AccountSharing` ruft nur den Client auf, der die Schlüssel prüft. `PeopleNames` legt eigene Namen für Personen in die verschlüsselten Einstellungen (`person-name:` und die Konto-ID). `AutoSharing` nimmt neue Fotos aus gewählten Ordnern oder Zeiträumen in ein Album auf, die Regel gilt nur auf diesem Gerät.
- `App/Search`: Suche nach Motiv, Text und Ort sowie ähnliche Bilder, alles auf dem Gerät mit Vision. `PhotoIndex` sieht die Fotos schonend durch, `NoteFile` legt die Ergebnisse verschlüsselt ab. Motive erkennt Vision nur auf einem echten iPhone, nicht im Simulator.
- `App/Import`: Google Takeout, Export von Ente Photos und Ordner. `ZipFile` traut keiner Angabe im Archiv, `ImportScan` ordnet die JSON-Dateien zu, `ImportRun` übernimmt eins nach dem anderen und merkt sich jedes Ergebnis.
- `Widget`, `Shared`: Das Widget liest nur verkleinerte Bilder aus der App Group, die `MemoryPictures` für zwei Wochen ablegt. Ist es ausgeschaltet oder nicht auf dem Home-Bildschirm, liegt dort kein Bild.
- `App/Screens/Backup`: Einrichten, Konto, Recovery Key ansehen und ersetzen, Hinweise zur Kontosicherheit, Status und Speicherplatz.

Die App legt Schlüssel und Token nur im Schlüsselbund ab, ohne Backup und nur für dieses Gerät. Eine Ausnahme gibt es: Laufen Uploads im Hintergrund weiter, bekommt iOS für jeden Teil einen Auftrag, in dem das Sitzungstoken als Header steht, und speichert ihn selbst, bis er fertig ist oder die App ihn beim nächsten Öffnen zurückholt. Schlüssel sind nie darin, die Teile sind vorher verschlüsselt. Als gesichert gilt ein Foto erst, wenn `localFiles()` für alle seine Teile `saved` meldet. Eine Datei ohne lesbares Vorschaubild wird trotzdem gesichert, mit einer grauen Fläche als Vorschau.

## Daten von anderen

- `Places.tsv`: Ortsnamen aus Natural Earth, gemeinfrei.
- `Motifs.tsv`: Selbst geschriebene deutsche Wörter zu den Motiven von Vision.
- Die Karte kommt von Apple. Die App sagt das vor dem ersten Öffnen und unter „Über die App“.

## Tests

- `Tests/`: Gruppieren nach Tagen, Zoomstufen, Suche, Entfernen des Aufnahmeorts aus Fotos und Videos, Import samt kaputten und bösartigen ZIP-Dateien. `ImportLibraryTests` legt bei jedem Lauf vier Aufnahmen und ein Album in der Mediathek an.
- `UITests/`: Ein Durchlauf durch die App mit Bildschirmfotos. Der Simulator braucht vorher Fotos, darunter welche vom Juni 2026, und den Zugriff darauf:

```
xcrun simctl addmedia booted *.jpg
xcrun simctl privacy booted grant photos app.pferdphotos.ios
```

Der Durchlauf legt Alben an und löscht bei jedem Start ein Foto. Nicht auf einem echten iPhone ausführen. `testAlbumSearch` legt neun Alben mit „Suche“ und vier Ziffern im Namen an und löscht alle Alben mit solchen Namen. Für `testVideo` muss ein Video in der Mediathek liegen, `testLargeLibrary` ist für einen Simulator mit einigen Tausend Bildern gedacht. `testMemories` braucht Fotos vom heutigen Tag aus früheren Jahren, `testWidget` legt das Widget auf den Home-Bildschirm. `testImport` braucht in der App „Dateien“ unter „Auf meinem iPhone“ eine `Takeout-Beispiel.zip`. `testMergeDuplicates` löscht Kopien und läuft nur mit `TEST_RUNNER_BACKUP_DELETE=1`.

### Gegen einen echten Server

`BackupServerTests` und `BackupWalkthroughTests` laufen nur, wenn diese Variablen gesetzt sind. Der Server braucht offene Registrierung und darf keinen Mailversand haben, denn die Tests lesen den Code aus seinem Log.

```
export TEST_RUNNER_BACKUP_SERVER=http://localhost:8080
export TEST_RUNNER_BACKUP_LOG=/pfad/zum/server.log
```

- `TEST_RUNNER_BACKUP_VIDEO=/pfad/video.mov`: Abbruch mitten im Hochladen und Fortsetzen. Das Video sollte mindestens 50 MB groß sein und liegt danach in der Mediathek des Simulators.
- `TEST_RUNNER_BACKUP_SLOW=http://localhost:8091` und `TEST_RUNNER_BACKUP_LONG_VIDEO=/pfad/lang.mp4`: misst Start und Sprünge eines Videos aus der Sicherung. Unter der Adresse muss derselbe Server mit gebremster Leitung antworten, das Video sollte 720p haben und mehrere Minuten dauern.
- `TEST_RUNNER_BACKUP_STORAGE=/pfad/zu/PHOTOS_STORAGE`: prüft, dass „Speicherplatz freigeben“ kein Foto anbietet, von dem auch nur ein Teil fehlt. Der Test entfernt dafür Dateien seines eigenen Kontos aus dem Speicher des Servers und braucht ein Live Photo in der Mediathek. Er lässt Alben „Ganz …“ mit Testfotos zurück.
- `TEST_RUNNER_SHARING_FOLDER=/pfad/leerer-ordner`: Links und Fernseher in einem echten Browser. Vorher in einem zweiten Terminal starten (braucht `pnpm install` und ein gebautes `web/dist`):

```
TEST_DATABASE_URL=postgres://…@127.0.0.1/testdatenbank node ios/scripts/test-browser.mjs /pfad/leerer-ordner
```

  Die Datenbank brauchen nur der Test, der die Wartezeit der Vertrauensperson zurückdreht, und der, der die Sitzung beendet. Ein anderer Rechner als dieser wird abgelehnt.
- `testSharingOwner` mit `testSharingGuest` und `testSharingMoreOwner` mit `testSharingMoreGuest` spielen zwei Personen. Beide Tests eines Paares müssen gleichzeitig auf zwei Simulatoren laufen, mit demselben leeren Ordner in `TEST_RUNNER_SHARING_FOLDER`.
- `testBeforeUpdate` und `testAfterUpdate` prüfen, dass eine neue Version die Daten einer älteren weiterführt. Der erste läuft mit der alten App (eine `.xctestrun`-Datei, deren `UITargetAppPath` auf sie zeigt), der zweite danach mit der neuen. Beide brauchen dieselbe Datei in `TEST_RUNNER_UPDATE_NOTE`, der erste legt sie an. Er löscht ein Foto aus der Mediathek des Simulators. Mit `TEST_RUNNER_UPDATE_SIGNED_OUT=1` meldet sich der zweite zuerst neu an. Dafür vorher alle Sitzungen des Kontos am Server beenden.
- `testSignInAgain` beendet mitten in einer Sicherung die Sitzung am Server und meldet sich neu an. Er braucht den Browser-Ordner von oben und einige tausend Fotos.
- `testMainPages` macht Bilder aller Hauptseiten, hell und dunkel.
- `TEST_RUNNER_BACKUP_DELETE=1`: `testPhotosOnlyInBackup` löscht wirklich **alle** Fotos des Simulators und braucht mindestens ein Video darunter. Danach neu mit `simctl addmedia` füllen.
- `TEST_RUNNER_BACKUP_LARGE=1`: `testLargeBackup` sichert eine große Mediathek und misst Start und Scrollen.
