# Pferd Photos: Bauplan und Sicherheitskonzept

Stand: 29.12.2026. Status: Der gemeinsame Kern und der Server sind gebaut, am Server werden noch Fehler behoben. Für die Oberfläche ist Entwurf 1 „Ruhe“ gewählt (`docs/entwuerfe/runde-3/1-ruhe.jpg`). **Reihenfolge der Apps: Zuerst wird nur die iPhone-App in `ios/` fertig. Android folgt erst, wenn sie abgenommen ist**, damit Änderungswünsche nicht doppelt umgesetzt werden. Die Android-App in `android/` zeigt bisher nur die Fotos auf dem Gerät und ruht.

## 1. Entscheidungen

| Thema | Entscheidung |
|---|---|
| Zielgruppe | Familie und Freunde, mehrere Konten pro Server |
| Code | Neu geschrieben, nichts aus Ente kopiert. Eigene Teile von easy-ente dürfen mit Erlaubnis von mschmidm übernommen werden |
| Lizenz | AGPL-3.0 mit Ausnahme für App Stores |
| Originalhinweis | Keine zusätzliche Pflicht |
| Apps | SwiftUI und Kotlin Compose mit gemeinsamem Rust-Kern |
| Server | Rust mit Postgres, Dateien auf Festplatte oder S3 |
| Anmeldung | E-Mail und Passwort, Passkey als zweiter Faktor, zusätzlich SSO |
| Wiederherstellung | Aus dem Dateispeicher, dazu optionale Zweitkopie und Vertrauensperson |
| Papierkorb | 30 Tage |
| Video | Original sofort abspielbar, dazu eine kleine Version |
| Webseite | Nur geteilte Links, keine volle Web-App |
| Name | Pferd Photos, bis zur Markenprüfung als Arbeitstitel |
| Version 1 | Alle Funktionen aus Abschnitt 6 |
| Später | Pferd Locker als eigene App (Abschnitt 9) |

Annahmen, die du noch ändern kannst: mindestens iOS 18 und Android 10, Oberfläche auf Deutsch und Englisch.

Gestaltung: sehr clean, keine Pferde in der App. Gebaut wird Entwurf 1 „Ruhe“.

## 2. Aufbau des Projekts

```
core/      Rust: Verschlüsselung, Dateiformat, Sync, lokale Datenbank
server/    Rust: API, Rechte, Speicher, Zweitkopie, Wiederherstellung
ios/       SwiftUI
android/   Kotlin Compose
web/       Seite für geteilte Links und Anzeige auf dem Fernseher
docs/      Bauplan, Dateiformat, Anleitung zum Selbsthosten
```

## 3. Sicherheitskonzept

### Wogegen es schützt

- Der Serverbetreiber oder ein Einbrecher auf dem Server kann keine Fotos, Namen, Orte, Alben oder Gesichter lesen.
- Eine manipulierte, gekürzte oder vertauschte Datei wird beim Entschlüsseln erkannt.
- Ein gestohlenes Konto kann Fotos nicht sofort endgültig löschen.

### Was der Server trotzdem sieht

E-Mail-Adresse, IP-Adresse, Anzahl und Größe der Dateien, Zeitpunkt von Uploads und wer mit wem teilt. Das gehört auch in die Datenschutzhinweise.

### Wogegen es nicht schützt

- Schadsoftware auf einem entsperrten Handy.
- Empfänger, die geteilte Fotos bereits gespeichert haben.
- Ein übernommener Server könnte Besuchern geteilter Links eine manipulierte Webseite ausliefern. Die Apps betrifft das nicht.

### Schlüssel

1. Jedes Konto hat einen zufälligen Hauptschlüssel, der nur auf den Geräten im Klartext existiert.
2. Aus dem Passwort entsteht mit Argon2id ein Schlüssel, der den Hauptschlüssel einpackt. Ein davon getrennter Wert dient zur Anmeldung. Das Passwort selbst verlässt das Gerät nie.
3. Der Recovery Key ist zufällig, 256 Bit lang und wird als Wortliste angezeigt. Auch er packt den Hauptschlüssel ein.
4. Jedes Album und jede Datei hat einen eigenen zufälligen Schlüssel.
5. Teilen zwischen Konten nutzt ein Schlüsselpaar, das klassische und quantensichere Verfahren kombiniert. Ein Sicherheitscode lässt sich zwischen zwei Personen vergleichen.
6. SSO bestätigt nur, wer du bist. Zum Entschlüsseln braucht ein neues Gerät das Passwort, den Recovery Key oder die Freigabe durch ein vorhandenes Gerät.

### Dateiformat

- Dateien werden in festen Blöcken mit XChaCha20-Poly1305 verschlüsselt. Jeder Block ist einzeln prüfbar, deshalb kann man in Videos springen.
- Blocknummer, Dateityp und Formatversion sind mitgeschützt. Die Gesamtlänge steht in den verschlüsselten Metadaten.
- Das Format bekommt eine Versionsnummer und feste Testwerte, die iOS, Android, Web und Server identisch bestehen müssen.
- Für die Verschlüsselung werden nur etablierte Bibliotheken benutzt, keine eigenen Verfahren.

### Regeln für den Server

- Jede Route prüft Anmeldung und Rechte zentral. Für jede Regel gibt es einen Test mit einem fremden Konto.
- Limits für Anmeldeversuche, Uploads und geteilte Links.
- Antworten verraten nicht, ob eine E-Mail-Adresse registriert ist.
- Endgültiges Löschen und Änderungen an Schlüsseln verlangen eine erneute Anmeldung.
- Wenige Abhängigkeiten, feste Versionen und bei jeder Änderung eine automatische Prüfung auf bekannte Lücken.
- `unsafe` ist im eigenen Servercode verboten.
- Vor der Nutzung durch andere sollte eine unabhängige Person die Verschlüsselung prüfen.

## 4. Wiederherstellung

### Datenbank gelöscht, Dateien noch da

Neben jeder Datei liegt eine kleine verschlüsselte Beilage mit Dateischlüssel und Metadaten. Pro Konto kommen dazu:

- der Hauptschlüssel, eingepackt mit dem Recovery Key. Die mit dem Passwort eingepackte Fassung liegt dort absichtlich nicht, weil man Passwörter erraten kann.
- ein verschlüsseltes Änderungsprotokoll mit regelmäßigen Gesamtständen für Alben, Personen, Stapel, Freigaben und Löschungen.

Ablauf:

1. Der Betreiber startet den Server mit leerer Datenbank im Wiederherstellungsmodus. Er liest den Speicher ein.
2. Jede Person gibt in der App ihren Recovery Key ein und beweist damit, dass ihr das Konto gehört.
3. Die App entschlüsselt den Stand, prüft ihn und setzt ein neues Passwort.
4. Passkeys, SSO und geteilte Links werden neu eingerichtet. Alte Links bleiben aus Sicherheitsgründen aus.

Ein Foto gilt erst als gesichert, wenn Datei und Beilage gespeichert sind. Erst dann bietet die App an, lokalen Platz freizugeben. Änderungen aus den letzten Sekunden vor dem Ausfall können fehlen.

### Weitere Fälle

- **Dateispeicher kaputt:** Die optionale Zweitkopie liegt an einem anderen Ort. Löschungen kommen dort verzögert an.
- **Passwort vergessen:** Recovery Key oder ein angemeldetes Gerät.
- **Beides verloren:** Eine vorher gewählte Vertrauensperson startet die Hilfe. Nach der Wartezeit bekommt sie Zugriff, vorher kannst du ablehnen. Die Wartezeit setzt der Server durch: Arbeiten Betreiber und Vertrauensperson zusammen, lässt sie sich umgehen.

Die Wiederherstellung läuft als automatischer Test: Bibliothek anlegen, Datenbank löschen, wiederherstellen, alles vergleichen.

## 5. Schnelligkeit

- Die Galerie liest nur aus einer lokalen verschlüsselten Datenbank und wartet nie auf das Netz.
- Jedes Foto hat eine winzige Vorschau, ein Rasterbild und eine Bildschirmgröße. Das Original lädt erst beim Zoomen oder Exportieren.
- Uploads laufen in Teilen und setzen nach Abbruch fort.
- Messziele: 100.000 Fotos ohne Ruckeln scrollen, Galerie nach dem Start unter 1 Sekunde sichtbar, Videostart im WLAN unter 1 Sekunde.

## 6. Funktionen in Version 1

### Video

- Das Original startet sofort und lässt sich spulen, ohne ganz geladen zu sein.
- Das Handy erzeugt mit der eingebauten Videohardware eine kleine Version in 720p H.264. Sie hilft bei langsamem Netz und in Browsern, die das Original nicht abspielen.
- Umrechnen läuft bevorzugt beim Laden im WLAN. Das Video ist auch vorher schon abspielbar.

### Geteilte Links

- Der Schlüssel steht hinter dem `#` im Link und wird nicht an den Server geschickt.
- Ein optionales Passwort fließt in den Schlüssel ein. Ohne Passwort reicht der Link nicht.
- Ablaufdatum, Widerruf und ein eigener Link pro Person.
- **In Fotos sichern:** Auf dem iPhone über das Teilen-Menü und „Bilder sichern“, bei großen Alben in mehreren Paketen. Auf Android als einzelne Dateien. Mit installierter App ein Tipp für alles.
- ZIP als zweite Option, direkt im Browser erzeugt.
- Gäste können ohne Konto hochladen. Neue Fotos landen in einem Eingang und erscheinen erst nach Freigabe. Größe und Anzahl sind begrenzt.
- Der Aufrufzähler speichert nur eine Zahl, keine Besucherdaten.

### Gesichter

- Erkennung nur auf dem Handy. Ergebnisse werden verschlüsselt zwischen Geräten abgeglichen.
- Bedienung nach dem Vorbild von easy-ente: Gruppen benennen, bis zu 5 Vorschläge, „nicht diese Person“, „schlechtes Foto“, zusammenführen, ignorieren und alles rückgängig machen.
- easy-ente verbessert vor allem das Zuordnen, nicht das Erkennungsmodell. Das Modell ist noch offen, weil Entes Modelle lizenzrechtlich nicht passen (Abschnitt 7).
- **Personen automatisch teilen:** Nur sichere Treffer werden geteilt. Vor dem Einschalten zeigt die App eine Vorschau, danach lässt sich jedes Foto zurückziehen.

### Duplikate und ähnliche Bilder

- **Exakt gleich:** Eine Kopie bleibt, die anderen kommen nach Bestätigung in den Papierkorb. Alben und Favoriten gehen auf die verbleibende Kopie über.
- **Ähnlich:** Nichts wird gelöscht. Die Bilder werden zu einem Stapel, in der Galerie erscheint nur das beste. Beim Öffnen sind alle anderen erreichbar, und der Stapel lässt sich auflösen.

### Zusätzlich beschlossen am 30.12.2026 (zuerst iPhone)

- **App-Sperre** mit Face ID oder Gerätecode, dazu gesperrte Alben.
- **Rückgängig** nach Archivieren, Verschieben und Löschen in der Sicherung. Löschen aus Apples Mediathek kann eine App nicht zurücknehmen.
- **Bearbeiten** ohne Verlust des Originals: Zuschneiden, Licht und Farbe, Verdecken, Zeichnen, Videos kürzen.
- **Karte „Wer mit wem“** nach dem Vorbild von easy-ente: Menschen, die oft zusammen auf Fotos sind, stehen nah beieinander.
- **Text im Bild** markieren und kopieren.
- **Aufräumen:** große Videos, unscharfe Bilder, alte Bildschirmfotos. Nichts ist vorausgewählt.
- **Reisealben** als Vorschlag, auf dem Gerät erkannt.
- **Sichern aus anderen Apps** über das Teilen-Menü.
- **Mitteilungen**, nur lokal erzeugt.
- **Nicht gebaut werden:** KI-Bildgeneratoren, Sticker und Filtersammlungen.

### Außerdem

- Alben, Favoriten, Archiv und geteilte Alben mit Kommentaren und Likes.
- Suche nach Bildinhalt auf dem Handy.
- Karte. Der Kartenanbieter sieht den betrachteten Ausschnitt, deshalb gibt es einen Hinweis und auf Android eine einstellbare Kartenquelle.
- Rückblicke und Widgets. Fotos auf dem Startbildschirm sind abschaltbar.
- Fernseher über Chromecast oder Browser mit Code. Der Fernseher bekommt nur Zugriff auf das gewählte Album, solange die Sitzung läuft.
- Import aus Ente und Google Takeout mit Datum, Ort und Alben.
- Alle Ansichten sind mit VoiceOver, TalkBack und großer Schrift bedienbar.

### Bewusst nicht dabei

Auth, Fotobuch, Collagen, Videoeditor, Empfehlungsprogramm, Haustiererkennung, Bezahlung, volle Web-App und Desktop-App.

## 7. Whitelabel, Lizenz und Recht

Dieser Abschnitt ist eine technische Recherche und keine Rechtsberatung.

### Whitelabel

- Eine Datei legt Name, Farben, Symbol, Serveradresse und Impressum fest.
- Ein sichtbarer Hinweis auf Pferd Photos ist nicht vorgeschrieben. Es gibt keine Zusatzklausel dafür.
- Die normalen Pflichten der AGPL bleiben: Urhebervermerke und Lizenztext erhalten, Änderungen kennzeichnen und Nutzern den Quellcode anbieten. Dafür zeigen „Über die App“ und die Linkseite Lizenz und Link zum Quellcode der jeweiligen Version.

### Eigener Code

- Aus Ente wird kein Code übernommen oder in eine andere Sprache übertragen.
- mschmidm hat laut Projektinhaber alle Rechte an easy-ente eingeräumt. Das gilt nur für die Teile, die mschmidm selbst geschrieben hat. Die Erlaubnis wird vor der ersten Übernahme schriftlich im Projekt abgelegt.
- **Nicht übernehmen, weil laut Kommentaren aus Ente kopiert oder danach gebaut:** `stream.go`, `stream_utils.go`, `crypto.go`, `similar.go`, das Gruppieren und die Vorschläge in `faces.go`, `sidewaysFace` in `library.go` sowie Teile von `people.go` und `api.go`.
- **Kandidaten zur Übernahme:** Bedienung und Oberfläche in `web/src`, Rückgängig-Funktion und Personenkarte. Jede Datei wird vorher einzeln auf fremde Teile geprüft. Fremde Pakete behalten ihre eigenen Lizenzen.
- Beide Quelltexte wurden für die Planung gelesen. Es ist also keine strenge Cleanroom-Entwicklung. Ab jetzt wird nach diesem Bauplan gebaut, nicht mit dem fremden Code daneben.
- Name, Logo, Texte und Bilder von Ente werden nicht benutzt. Beim Import heißt es sachlich „Import aus Ente Photos“.
- mschmidm wird als Urheber der übernommenen Teile genannt.

### App Store

- Die FSF hält die GPL und die Bedingungen des App Stores für unvereinbar. [Signal](https://signal.org/blog/license-update/) hat dafür eine Zusatzerlaubnis ergänzt, das machen wir auch.
- Sie gilt nur für Code, dessen Rechte wir haben. Beiträge anderer müssen ihr zustimmen, und fremder GPL- oder AGPL-Code kommt nicht in die Apps.
- Die Zusatzerlaubnis muss auch nötige Bausteine von Apple und Google abdecken, etwa für Chromecast.

### Modelle für Gesichter und Suche

| Modell | Lizenz laut Anbieter | Ergebnis |
|---|---|---|
| YOLOv5-Face (Entes Gesichtssuche) | GPL-3.0 | Nicht verwenden |
| InsightFace, z. B. buffalo_l | Nur nicht kommerzielle Forschung | Nicht verwenden |
| MobileCLIP (Entes Bildsuche) | Nur Forschung, keine Produktentwicklung | Nicht verwenden |
| YuNet (Gesichter finden) | MIT | Kandidat, mit WIDER FACE trainiert. Datensatzlizenz prüfen |
| SFace (Gesichter vergleichen) | Apache 2.0 bei OpenCV, im Originalprojekt keine Lizenz angegeben | Erst nach Klärung verwenden |
| SigLIP 2 (Bildsuche) | Apache 2.0 | Bevorzugter Kandidat, Größe und Tempo testen |

Offen bleibt damit das Modell zum Vergleichen von Gesichtern. Ist SFace nicht zu klären, brauchen wir eine schriftliche Erlaubnis, eine gekaufte Lizenz oder ein anderes sauber lizenziertes Modell. Ohne geklärtes Modell wird die Gesichtserkennung nicht veröffentlicht.

### Weitere Bausteine

- Eine automatische Prüfung lässt nur freigegebene Lizenzen zu. Die App zeigt eine Liste aller Bausteine mit ihren Lizenzen.
- Videos werden mit den Funktionen des Betriebssystems umgerechnet. FFmpeg und x264 werden nicht mitgeliefert, das vermeidet GPL-Code und eigene Codec-Patentfragen.
- Karten zeigen die vorgeschriebene Quellenangabe.

### Name

- „PFERD“ ist eine [eingetragene Marke](https://trademark.justia.com/owners/august-ruggeberg-gmbh-co-kg-4007890) der August Rüggeberg GmbH & Co. KG für Werkzeuge. Eine App mit unserem Namen war bei einer einfachen Suche nicht zu finden.
- Vor Logo, Domain und Store-Eintrag werden DPMA und EUIPO nach Software und Onlinediensten durchsucht. Bis dahin ist „Pferd Photos“ ein Arbeitstitel und steht nur an einer Stelle im Code.

### Datenschutz

- Rein private und familiäre Nutzung kann unter die Haushaltsausnahme der DSGVO fallen. Wie weit sie reicht, [klärt gerade der EuGH](https://www.beck-aktuell.de/heute-im-recht/rechtsprechung/bgh-izr25625-izr28925-dsgvo-haushaltsausnahme-eugh-vorlage-reichweite-2026-09-17). Ein größerer Freundeskreis oder ein öffentliches Angebot braucht eine eigene Prüfung.
- Gesichtserkennung ist anfangs aus, wird verständlich erklärt und lässt sich samt allen Gesichtsdaten löschen.
- Konto löschen und Daten exportieren sind eingebaut. Impressum und Datenschutzhinweise kann jeder Betreiber eintragen.

### Vor der Veröffentlichung anwaltlich prüfen

1. Lizenztext mit App-Store-Ausnahme und die Erlaubnis von mschmidm.
2. Name und Marke.
3. Gesichtsmodell und Datenschutz bei Gesichtserkennung.

## 8. Reihenfolge

Version 1 erscheint erst mit allem. Gebaut wird in Schritten, die du einzeln testen kannst.

1. **Kern (fertig):** Dateiformat, Schlüssel und Testwerte. Beschreibung in `docs/krypto-format.md`.
2. **Server:** Konten, Rechte, Upload, Speicher und Start per Docker Compose.
3. **Apps, Grundlage:** Anmeldung, Backup, Galerie, Alben und Papierkorb auf iOS, nach der Abnahme auch auf Android.
4. **Wiederherstellung:** Aufbau aus dem Speicher, Zweitkopie und Vertrauensperson.
5. **Teilen und Video:** Links, Webseite, Gästeupload, Streaming, Kommentare und Likes.
6. **Erkennung:** Gesichter, Bildsuche, Duplikate, Stapel und automatisches Teilen.
7. **Rest:** Import, Karte, Rückblicke, Widgets, Fernseher, SSO und Whitelabel.
8. **Freigabe:** Sicherheitsprüfung, rechtliche Prüfung, Test mit großer Bibliothek und Anleitung zum Selbsthosten.

Schritt 4 kommt früh, weil sich das Speicherformat später nur schwer ändern lässt.

### Version 1 ist fertig, wenn

- eine Bibliothek nach gelöschter Datenbank vollständig zurückkommt,
- in Datenbank, Speicher und Logs keine lesbaren Fotodaten auftauchen,
- kein Konto auf fremde Daten zugreifen kann,
- iOS, Android und Web dieselben Dateien lesen,
- die Messziele aus Abschnitt 5 auf echten Geräten erreicht sind.

## 9. Später: Pferd Locker

Eigene App für Dokumente, Notizen, Orte und Notfallkontakte. Ohne Zugangsdaten. Geschützt mit Face ID oder Gerätecode. Dazu Scannen, Textsuche, Ablauf-Erinnerungen und Teilen. Locker nutzt dasselbe Konto und denselben Rust-Kern. Das Dateiformat bekommt deshalb von Anfang an ein Feld für die App.

## 10. Was du später brauchst

- Apple-Entwicklerkonto und Google-Play-Konto für die Veröffentlichung.
- Eine Domain mit HTTPS und einen E-Mail-Versand für den Server.
- Ein echtes iPhone und ein echtes Android-Gerät, weil Backup im Hintergrund und Videohardware im Simulator nicht aussagekräftig sind.
