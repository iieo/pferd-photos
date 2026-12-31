# easy-ente im Vergleich mit unserer iPhone-App

Stand 30.12.2026. easy-ente Commit `02939a8` (v0.2.0). Ente Commit `d19c956`.

**Wie geprüft wurde**
- easy-ente: Code gelesen und den Demomodus lokal ohne Konto gestartet. Zuordnen, Ablehnen, „Bad photo“, Ignorieren, Zusammenführen und Rückgängig liefen dort über die Schnittstelle. Vier Ansichten als Bild angesehen. Die Klicks selbst sind nicht durchgespielt, die Tippzahlen stammen aus dem Code.
- Ente: nur Code gelesen, nicht gestartet. Nichts darüber stammt aus der Erinnerung.
- Unsere App: nur gelesen. Mehrere Dateien sind gerade in Umbau, Zeilennummern können sich verschieben.

**Herkunft der Ideen**
- **[M]** Der easy-ente-Code dazu liegt in `web/src` oder in den Rückgängig-Teilen des Servers und ist nach heutigem Stand von mschmidm. Vor einer Übernahme jede Datei nach `docs/bauplan.md`, Abschnitt 7 prüfen.
- **[S]** Selbst schreiben. Der Code stammt ganz oder teilweise von Ente oder ist gesperrt.
- Auf dem iPhone schreiben wir die Oberfläche ohnehin in Swift. Übernommen wird also die Bedienidee, kaum Code.

Pfade ohne Zusatz beziehen sich in Teil 1 auf easy-ente, `web/src/` ist dort weggelassen.

---

## 1. Wie easy-ente es macht

### 1.1 Gesichter benennen

Eine Seite, eine Gruppe, eine Frage: „Who is this?“

1. Oben steht „14 groups of faces to go“ mit einem Balken für den Anteil sortierter Gesichter (`faces.js:340-349`).
2. Links ist die Gruppe zu sehen: ein großes Gesicht und bis zu 11 kleine. „+17“ öffnet den Rest, höchstens 240 (`faces.js:38`, `:319-333`).
3. Daneben stehen bis zu 5 Vorschläge. Jeder zeigt das Gesicht der Person, das dieser Gruppe am ähnlichsten ist, dazu den Namen und ein Wort: Very likely, Likely, Maybe oder Unlikely (`faces.js:240-246`, `:394-406`). Nur ein wahrscheinlicher erster Vorschlag wird hervorgehoben (`:261`).
4. Ein Tipp auf den Namen ordnet die ganze Gruppe zu. Die nächste erscheint sofort, gespeichert wird im Hintergrund (`answer`, `faces.js:450-482`, dann `POST /api/faces/assign`).

| Was die Person will | Weg | Tipps |
|---|---|---|
| Vorschlag stimmt | Name antippen | 1 |
| Neue Person | Feld, Name tippen, bestätigen (`:407-418`, `/api/faces/new-person`) | 2 und Tippen |
| Kein Vorschlag, Person gibt es schon | Eine der 12 häufigsten Personen antippen (`:308-317`) | 1 |
| Kenne ich nicht | „I don't know them“ (`/api/faces/ignore`) | 1 |
| Später | „Skip“, am Ende wird noch einmal gefragt (`:584`, `:354-380`) | 1 |
| Falsches Gesicht in der Gruppe | Bild antippen, dann normal antworten (`:590`) | 1 je Bild |
| Vorschlag ist falsch | „Not Anna“ (`:519`, `/api/faces/reject`) | 1 |
| Vergleichsbild taugt nichts | „Bad photo“ (`:534`, `/api/people/exclude-faces`) | 1 |
| Letztes rückgängig | „Undo“ in der Meldung oder Taste Z | 1 |
| Alle nur einmal Gesehenen ignorieren | Optionen, Eintrag, bestätigen (`:695-735`) | 3 |

**Feinheiten, die den Unterschied machen**
- Ausgelassene Gesichter gehen nicht verloren. Sie werden eine eigene Gruppe am Ende, und dort wird die gerade getrennte Person nicht wieder vorgeschlagen (`takeOff :485`, `leftOver :507`).
- Nach „Not Anna“ bleibt die Gruppe stehen. Ersatzvorschläge kommen hinten dran, damit unter dem Finger nichts verrutscht (`:545-590`).
- „Bad photo“ nimmt das Gesicht aus der Erkennung, das Foto bleibt bei der Person (`internal/app/faces_actions.go:323-354`). In der Demo sank die Zahl der Gesichter von 30 auf 29.
- Taucht dasselbe Gesicht bei vier oder mehr Gruppen als Vorschlag auf, hebt easy-ente „Bad photo? Seen in N groups“ hervor (`keepsComingUp :247-258`).
- Ein zweiter Klick innerhalb von 180 ms zählt nicht. So beantwortet ein Doppelklick nicht aus Versehen die nächste Gruppe (`:599-606`).
- Bilder der nächsten 5 Gruppen sind schon geladen (`:198-213`).
- Tipps erscheinen im passenden Moment, höchstens zwei bis vier Mal, und lassen sich abschalten (`:280-306`).
- Reihenfolge: zuerst die leichtesten, wahlweise die mit den meisten Fotos. Wer nur einmal vorkommt, ist zunächst ausgeblendet (`:25`, `:222-232`).
- Unten liegt eine Leiste der nächsten 14 Gruppen zum Springen (`:424-443`).
- Ignorierte lassen sich später erneut durchsehen, mit Vorschlägen (`:669`, `internal/app/faces_ignored.go`).

Leere Zustände: „Sorting your faces …“, „Everyone has a name“ mit dem Angebot, nur einmal Gesehene zu zeigen, „Nothing ignored here“ und „That didn't load“ mit „Try again“.

Herkunft: Ablauf und Oberfläche [M]. Gruppieren, Vorschläge und Wahrscheinlichkeit [S].

### 1.2 Personen

- **Übersicht:** nach Zahl der Fotos sortiert, Suche ohne Rücksicht auf Akzente, „Show N ignored groups“ (`people.js:44-102`). [M]
- **Seite einer Person:** Unter „Is this really Anna?“ stehen die Gesichter zuerst, die am wenigsten passen (`people.js:19`, `:132-158`). Fehler muss man also nicht suchen. [M] für die Ansicht, der Abstand selbst ist [S].
- **Falsches entfernen:** Gesicht antippen, dann „Not Anna“ oder „Bad photo“. Es verschwindet sofort, die Scrollposition bleibt (`:164-176`, `dropFaces :299`). Zwei Tipps.
- **Profilbild:** genau ein Gesicht wählen, „Use as profile picture“.
- **Umbenennen:** Ein doppelter Name löst eine einmalige Warnung mit Hinweis aufs Zusammenführen aus (`:232-265`).
- **Zusammenführen:** Namen eingeben, Vorschau „Both become X, with N photos“ lesen, bestätigen (`:266-296`). In der Demo wurden aus 89 und 80 zusammen 169, danach vollständig zurückgenommen.
- **Schwäche:** Von dieser Seite lässt sich ein Foto nicht groß öffnen. Man sieht nur eine Vorschau beim Darüberfahren, und die gibt es auf dem iPhone nicht.

### 1.3 Rückgängig und Speichern

- Jede Antwort steht sofort auf dem Bildschirm und wandert in eine Warteschlange. Rückgängig reiht sich hinter seiner Änderung ein (`changes.js`). [M]
- Der Server hebt den alten Stand jeder berührten Person auf, bis zu 50 Schritte (`internal/app/faces_actions.go:106-182`). [M]
- Scheitert das Speichern, kommt die Gruppe zurück: „Not saved: … The photos are back on screen.“ Auch ein halb gespeicherter Schritt lässt sich zurücknehmen.
- Die Startseite zeigt die letzten 4 Änderungen, bei der neuesten steht „Undo“ (`home.js`).
- In der Demo nahm Rückgängig Zuordnen, Ablehnen, „Bad photo“, Ignorieren und Zusammenführen korrekt zurück. Ein veralteter Schritt wird mit „nothing to undo“ abgewiesen.

### 1.4 Ähnliche Bilder

1. Beim ersten Mal kommt eine Frage mit echtem Beispiel: „Which copy would you like to keep?“ Zu jeder Antwort steht der gewonnene Platz (`similar.js:128-139`).
2. Drei Reiter: Copies, Very alike, A bit alike.
3. Nur echte Kopien sind vorgemerkt. Favoriten nie, und eines bleibt immer (`keepers.js:47-73`).
4. Ein Tipp aufs Bild wechselt zwischen Behalten und Papierkorb. Liegen die Aufnahmen über eine Minute auseinander, warnt „Taken 60 min apart, look closely“ (`similar.js:117-127`).
5. „Compare“ legt zwei Fotos übereinander, mit verschiebbarer Trennlinie und gemeinsamem Zoom (`compare.js`).
6. Unten steht „20.5 MB to free up in 37 photos“. Die Nachfrage sagt offen, wenn Originale dabei sind (`similar.js:298-325`).

Rückgängig gibt es hier nicht, nur 30 Tage Papierkorb. Oberfläche [M], die Suche nach ähnlichen Bildern (`similar.go`) [S].

### 1.5 Die übrigen Bereiche

| Bereich | Was easy-ente hat |
|---|---|
| Karte | Keine Landkarte, sondern „Who's with whom“: wer mit wem auf Fotos ist, gemeinsame Fotos nach zwei Tipps (`map.js`, `internal/app/people_graph.go`). [M] |
| Galerie | Keine. |
| Auswahl | Nur Gesichter einer Person, mit Umschalttaste auch Bereiche. |
| Betrachter | Erst Vorschau, dann Original, ein Tipp schließt (`ui.js:286-326`). Kein Wischen, Zoom nur im Vergleich. |
| Suche | Nur Namen. Treffer am Anfang stehen vorn (`library.js:50-68`). |
| Tastatur | Jede Antwort hat eine Taste: 1 bis 5, N, I, Leertaste, Z (`faces.js:760-817`). |
| Rückmeldung | Meldung für Vorleseprogramme lesbar, 8 Sekunden mit Rückgängig, 10 bei Fehlern (`ui.js:14-24`). |
| Tempo | Antwort sofort, Vorladen, Nachladen vor dem Ende der Liste. |

---

## 2. Was daran besser ist als bei Ente

1. **Der Weg beginnt bei der Aufgabe.** Ente beginnt bei einzelnen Gruppen: öffnen, Banner antippen, Formular ausfüllen, speichern (`cluster_page.dart`, `save_or_edit_person.dart`). Bei easy-ente folgt eine Frage auf die nächste.
2. **Die Frage passt zur Lage.** Ente fragt in den Vorschlägen je Person „Ist das Anna?“ mit Ja und Nein (`person_cluster_suggestion.dart`). Ein Nein sagt noch nicht, wer es ist. easy-ente zeigt bis zu fünf Namen auf einmal.
3. **Niemand wartet.** Ente sperrt die Knöpfe bis zum Speichern und lädt nach einem Nein die Vorschläge neu.
4. **Rückgängig gilt überall bei Personen.** Bei Ente fand ich es nur auf der Seite mit den Vorschlägen (`person_cluster_suggestion.dart:551`). Angstfrei tippt man nur, wenn ein Fehler nichts kostet.
5. **Zweifelhafte Gesichter kommen zuerst.** Das ist der schnellste Weg, eine Person sauber zu bekommen.
6. **„Bad photo“ behebt die Ursache.** Ein unscharfes Gesicht verdirbt sonst Vorschlag um Vorschlag.
7. **Ignorieren kostet einen Tipp.** Ente fragt vorher nach (`cluster_app_bar.dart:272`).
8. **Beim Aufräumen steht der gewonnene Platz dabei**, und der Vergleich zeigt Unterschiede direkt.

Ente bleibt besser bei Galerie, Betrachter und Suche. Die drei Reiter für ähnliche Bilder und die Vorauswahl gibt es dort ebenfalls.

---

## 3. Lücken in unserer App

### 3.1 Haben wir schon gleich gut oder besser

| Bereich | Datei unter `ios/App` |
|---|---|
| Quadratisches Raster, Zoom mit zwei Fingern, Ziehen zum Auswählen, ganzer Tag | `Grid/PhotoGridView.swift` |
| Betrachter mit Wischen und Zoom, Info durch Hochziehen | `Screens/PhotoPager.swift` |
| Suche nach Motiv, Text, Ort und Datum auf dem Gerät | `Screens/SearchView.swift`, `Search/` |
| Landkarte mit Einwilligung | `Screens/MapScreen.swift` |
| Bytegleiche Doppelte, Alben und Favorit gehen auf das bleibende Foto über | `Screens/DuplicatesScreen.swift` |
| Stapel ähnlicher Fotos, ohne Löschen zu drängen | `Screens/StackPage.swift` |
| Meldungen werden vorgelesen | `Support/PhotoActions.swift` |

### 3.2 Was fehlt, nach Nutzen sortiert

| Nr. | Lücke | Vorschlag fürs iPhone | Aufwand | Herkunft |
|---|---|---|---|---|
| 1 | Keine Oberfläche für Gesichter | Entwurf in Teil 4 | groß | Ablauf [M], Erkennung [S] |
| 2 | Kein Rückgängig. „Stapel auflösen“ wirkt sofort und ohne Meldung | Die Meldung bekommt „Rückgängig“. Zuerst für Stapel auflösen, aus Album entfernen und archivieren, danach für Album hinzufügen und Favorit | mittel | [M] |
| 3 | Datenschicht für Gesichter hat Fehler, siehe 4.9 | Vor der Oberfläche beheben | mittel | selbst |
| 4 | Menüpunkt „Personen“ meint Kontakte | In „Kontakte“ umbenennen, auch im Hinweis in `Sharing/SafetyCode.swift:56`. Gesichter heißen „Menschen“ wie in Entwurf 1 „Ruhe“ | klein | selbst |
| 5 | Suche und Bildinfo kennen keine Menschen | Name als Suchwort, auch zwei zusammen: „Anna Ben“ zeigt gemeinsame Fotos. In der Bildinfo die Zeile „Auf diesem Foto“ | mittel | [M] für die Idee „zusammen“ |
| 6 | Kein Vergleich bei Stapeln | Im Stapel „Vergleichen“: zwei Fotos übereinander, Trennlinie mit dem Finger, Zoom für beide. Darunter „Dieses zeigen“ | mittel | [M] |
| 7 | Doppelte ohne Angabe zum Platz | „37 Kopien löschen, 212 MB frei“, größte Gruppen zuerst | klein | [M] |
| 8 | Kleinere Kopien, etwa aus Messengern, werden nicht gefunden | Zweiter Abschnitt „Kleinere Kopien“, nichts vorgemerkt, Größe und Maße daneben, Warnung bei anderer Aufnahmezeit | groß | Oberfläche [M], Suche [S] |
| 9 | Kein Hinweis, dass etwas zu tun ist | Eine Zeile in der Suche: „Gesichter benennen, 11“. Keine Zahl am App-Symbol | klein | [M] |

Zu Nr. 7: Bei bytegleichen Dateien bringt die Wahl der Kopie fast nichts, die Bilder sind identisch. Ein Auswahlknopf wäre nur Ballast. Bei Nr. 8 ist sie dagegen nötig.

Zu Nr. 2: Die Meldung liegt heute unten und lässt sich nicht antippen (`PhotoActions.swift:289`). Mit einem Knopf darin würde etwas Bedienbares von unten kommen. Sie sollte deshalb oben unter der Titelzeile stehen und bleiben, bis man weiterarbeitet oder sie schließt.

### 3.3 Was wir bewusst anders machen

- Einfarbig statt Grün und Rosa. Der sichere Vorschlag ist fett gesetzt, nicht bunt.
- Keine Schieberegler für Unschärfe und Trefferquote. Gute Voreinstellungen reichen.
- Neu entschieden am 30.12.2026: Die Karte „Wer mit wem“ kommt doch, als zweite Ansicht der Seite „Menschen“. Ihre Ringe sind die einzige Ausnahme von einfarbig, weil Farbe dort Freundeskreise zeigt. Die Kreise stehen auch als Text da. „Oft zusammen mit“ bleibt zusätzlich, und die Liste „Am häufigsten zusammen“ zeigt dasselbe wie die Karte und lässt sich vorlesen.
- Keine Tastenkürzel im Bild. Mit angeschlossener Tastatur können sie unsichtbar funktionieren.
- Alles öffnet sich als ganze Seite, nichts von unten.
- Kein Drängen zum Löschen.

### 3.4 Zwei Stellen zum Entscheiden

- `Screens/MenuView.swift:109`: Die Bildgröße hat im Menü Plus und Minus. Die Übersicht ist frei davon. Für Menschen, die nicht mit zwei Fingern zoomen können, würde ich es behalten.
- `Screens/PhotoPager.swift:102`: Das Menü „…“ enthält „Informationen“. Entschieden war: nur hochziehen, kein Knopf. Die Aktion für VoiceOver in Zeile 412 bleibt auch ohne diesen Eintrag. Wer ohne VoiceOver nicht wischen kann, verlöre damit aber den Weg.

---

## 4. Entwurf: Menschen und Gesichter auf dem iPhone

### 4.1 Grundsätze

- Eine Frage pro Seite, ein Tipp pro Antwort.
- Jede Antwort lässt sich zurücknehmen, deshalb fragt die App selten nach.
- Gesichter heißen „Menschen“, Konten heißen „Kontakte“.
- Erkannt wird nur auf dem Gerät. Am Anfang ist alles aus.
- Solange kein geklärtes Modell in der App steckt, ist nichts davon sichtbar.
- Der Entwurf hängt nicht am Modell. Er braucht je Gesicht einen Kasten, eine Güte und einen Vergleichswert, dazu eine Einstufung in vier Wörter.

### 4.2 Einstieg

**Suche**, unter dem Suchfeld:
- Überschrift „Menschen“, rechts „Alle“.
- Eine Reihe Gesichter mit Namen, die häufigsten zuerst.
- Darunter eine Zeile „Gesichter benennen“ mit der Zahl der Gruppen. Bei null fehlt sie.

Ist die Erkennung aus, steht dort eine Zeile „Menschen in deinen Fotos finden“. Wer sie wegtippt, findet sie im Menü unter „Gesichter“ wieder.

**Bildinfo:** Zeile „Auf diesem Foto“ mit Gesichtern. Ein Tipp öffnet die Person, bei Unbenannten die Seite „Wer ist das?“.

### 4.3 Seite „Gesichter“ (Einwilligung)

> **Menschen in deinen Fotos**
> Dein iPhone sucht Gesichter und legt ähnliche zusammen. Die Namen gibst du ihnen.
>
> Das passiert nur auf diesem Gerät. Namen und Gesichtsdaten werden verschlüsselt gesichert, damit deine anderen Geräte sie auch haben. Der Server kann sie nicht lesen.
>
> **Einschalten**
> Nicht jetzt

Danach zeigt dieselbe Seite den Stand:
- „1.240 von 8.300 Fotos durchgesehen“
- „Pausiert. Geht weiter, wenn das iPhone lädt.“ Der Grund muss der echte sein, wie bei `Screens/Search/IndexProgress.swift`.
- Schalter „Gesichter erkennen“. Beim Ausschalten bleiben Namen und Gruppen, neue Fotos werden nicht mehr durchgesehen.
- „Alle Gesichtsdaten löschen“ mit Nachfrage: „Alle Namen und Gruppen werden auf allen deinen Geräten gelöscht. Deine Fotos bleiben.“ Das ist der einzige Schritt ohne Rückgängig.

Ohne Sicherung: „Dafür brauchst du die Sicherung. Dort liegen die Namen verschlüsselt.“ mit dem Knopf „Sicherung einrichten“. Ob es auch ohne Konto gehen soll, ist noch zu entscheiden, siehe 4.10.

### 4.4 Seite „Wer ist das?“

```
‹            Noch 11 Gruppen            ↶
Wer ist das?
[ großes Gesicht ] [Gesicht][Gesicht]
                   [Gesicht][ +31   ]
37 Fotos. Tippe auf ein Bild, das nicht passt.

(Bild)  Mia     Sehr wahrscheinlich     …
(Bild)  Anna    Vielleicht              …
(Bild)  Ben     Unwahrscheinlich        …

[ Anderer Name ]   [ Kenne ich nicht ]
              Später
```

**Antworten**
- **Zeile antippen:** ordnet alle gezeigten Fotos zu, die nächste Gruppe erscheint.
- **Bild in der Gruppe antippen:** Es wird blass und bekommt ein durchgestrichenes Zeichen, nicht nur weniger Farbe. Der Text wechselt zu „2 ausgelassen. Danach fragen wir gesondert.“ mit „Alle wieder dazu“.
- **Bild gedrückt halten:** zeigt das ganze Foto mit Datum, das Gesicht ist umrandet. Dasselbe bietet VoiceOver als Aktion.
- **„+31“:** öffnet alle Gesichter der Gruppe als Seite. Auslassen geht auch dort.
- **„…“ in der Zeile:** „Nicht Mia“ und „Schlechtes Vergleichsbild“. Beide lassen die Gruppe stehen.
- **Kenne ich nicht:** legt die Gruppe unter „Ausgeblendete“ ab.
- **Später:** stellt die Gruppe ans Ende.

**Regeln**
- Höchstens 5 Vorschläge. Der erste ist nur dann fett, wenn er mindestens wahrscheinlich ist.
- Während eine Gruppe zu sehen ist, ändert sich nichts von selbst. Ersatzvorschläge kommen unten dazu.
- Ohne Vorschlag stehen dort bis zu 5 häufige Menschen unter „Oft auf deinen Fotos“, ohne Einstufung.
- Steht dasselbe Vergleichsbild viermal falsch da, erscheint einmal: „Dieses Bild von Mia passt oft nicht. Nicht mehr zum Vergleichen nehmen?“
- Nach einer Antwort nimmt die neue Gruppe 0,3 Sekunden lang keine Tipps an.
- Zuerst kommen die sicheren Gruppen, dann die großen. Nur einmal Gesehene bleiben außen vor.
- Die Knöpfe unten gehören fest zur Seite, sie fahren nicht herein.

**Rückgängig**
- Unter der Titelzeile steht nach jeder Antwort „37 Fotos zu Mia hinzugefügt“ mit „Rückgängig“. Die Zeile bleibt bis zur nächsten Antwort und hat keinen Zeitablauf.
- Der Pfeil oben rechts nimmt Schritt für Schritt mehr zurück. Ohne Schritte fehlt er.
- Danach steht die Gruppe wieder da, samt ausgelassenen Bildern.

**Zustände**

| Lage | Text |
|---|---|
| Erste Gruppen fehlen noch | „Gesichter werden gesucht. 1.240 von 8.300 Fotos sind durchgesehen.“ |
| Fertig | „Alle haben einen Namen.“ Darunter „Nur einmal Gesehene ansehen“, falls es welche gibt |
| Nur Zurückgestelltes übrig | „6 Gruppen hast du auf später gelegt.“ mit „Jetzt ansehen“ |
| Speichern gescheitert | „Nicht gespeichert. Die Fotos stehen wieder hier.“ mit „Noch einmal versuchen“ |
| Gruppe auf anderem Gerät beantwortet | „Auf einem anderen Gerät schon benannt.“, dann die nächste |
| Bild nicht ladbar | Platzhalter, die Antworten funktionieren weiter |

Fehlendes Netz ist kein Fehler. Gespeichert wird zuerst auf dem Gerät.

### 4.5 Seite „Name“

- Textfeld „Name“, Tastatur offen, darunter vorhandene Menschen passend zur Eingabe.
- Letzte Zeile: „‚Lena‘ neu anlegen“. Die Eingabetaste nimmt nur einen genau gleichen Namen, sonst legt sie neu an.
- Gibt es den Namen schon: „Es gibt schon eine Lena mit 48 Fotos.“ mit „Dieselbe Person“ und „Andere Person“.
- Leere Eingabe: kein Knopf.

### 4.6 Seite „Menschen“

- Quadratische, gleich große Gesichter, darunter Name und Zahl. Häufigste zuerst.
- Suchfeld ab 12 Menschen.
- Am Ende „Ausgeblendete, 14“. Dort hat jede Gruppe „Doch benennen“.
- Leer: „Noch niemand hat einen Namen.“ mit „Gesichter benennen“.

### 4.7 Seite einer Person

- Titel ist der Name, darunter „286 Fotos“. Das normale Raster mit Zoom, Auswahl und Betrachter.
- Gibt es zweifelhafte Gesichter, steht oben eine Zeile: „Ist das wirklich Anna?“ mit der Zahl.
- „…“ enthält Umbenennen, Profilbild wählen, Mit anderer Person zusammenführen, Ausblenden.
- Unter dem Titel eine Zeile „Oft zusammen mit Ben, Mia“. Ein Tipp auf den Namen zeigt gemeinsame Fotos.

**„Ist das wirklich Anna?“**
- Gesichter im Raster, das unpassendste zuerst. Tippen wählt aus, gedrückt halten zeigt das Foto.
- Aktionen: „Nicht Anna“ und „Schlechtes Vergleichsbild“.
- „Die anderen stimmen“ bestätigt den Rest, damit er nicht wieder auftaucht. Das fehlt bei easy-ente.
- Entfernte Gesichter kommen als eigene Gruppe zu „Wer ist das?“.

**Profilbild:** eigene Seite, ein Tipp genügt.

### 4.8 Seite „Zusammenführen“ und VoiceOver

1. Liste der Menschen, ähnlichste zuerst, mit Suche.
2. Vorschau mit beiden Gesichtern: „Beide heißen dann Anna. Zusammen 312 Fotos.“ Haben beide einen Namen, wählt man ihn hier.
3. „Zusammenführen“. Danach zurück zur Person mit „Rückgängig“ oben.

Fotos mit beiden Menschen zählen nur einmal. Zeigen auffällig viele Fotos beide zugleich, warnt die Vorschau: „Auf 9 Fotos sind beide zu sehen. Sind es wirklich dieselben?“

**VoiceOver und Bedienbarkeit**
- Die Gruppe ist ein Element: „Gruppe mit 37 Fotos, noch 11 Gruppen“. Einzelne Gesichter erreicht man über „+31“.
- Eine Zeile liest sich „Mia, sehr wahrscheinlich, 412 Fotos“. Aktionen: Nicht Mia, Schlechtes Vergleichsbild, Vergleichsbild zeigen.
- Nach einer Antwort wird sie angesagt, dann springt der Fokus auf „Wer ist das?“. Das Rückgängig liegt direkt davor.
- Ausgelassene Bilder melden sich als „ausgelassen“.
- Alle Flächen haben mindestens 44 Punkt. Bei großer Schrift steht alles untereinander, auch die Knöpfe.
- Der Wechsel ist ein kurzes Überblenden, bei reduzierter Bewegung ohne Animation.

### 4.9 Daten: was da ist und was fehlt

**Vorhanden** in `client/src/records.rs:393-690` und bis Swift durchgereicht: Menschen anlegen, umbenennen, ausblenden, Titelbild setzen, zusammenführen und trennen, dazu Gesichter speichern, zuordnen, ablehnen, als schlecht merken und alles löschen. `docs/datenmodell.md` beschreibt die Datensätze `person` und `faces`. Eine Gruppe ohne Namen ist eine `person` ohne Namen. In `core/` gibt es nichts Eigenes für Gesichter, dort liegt die Verschlüsselung.

Vorsicht beim Namen: Die Tabelle `people` in `client/src/db.rs` enthält Kontakte, keine Menschen auf Fotos.

**Was verschlüsselt gespeichert wird**
- `person`: Name, sichtbar oder ausgeblendet, Titelbild, zusammengeführt mit.
- `faces` je Foto: Kasten, Güte, Vergleichswert, Modell, Person, von Hand bestätigt, abgelehnte Menschen, schlechtes Vergleichsbild.
- Neu: abgelehnte Vorschläge je Gruppe.
- Einstellung an oder aus, je Gerät.

Nur auf dem Gerät: „Später“, die Schritte fürs Rückgängig und fertige Gesichtsausschnitte. Der Server sieht Kennung und Größe der Datensätze, nicht ihre Art.

**Vor der Oberfläche zu beheben** (durch Lesen gefunden, nicht mit Tests nachgestellt)
1. „Schlechtes Vergleichsbild“ nimmt das Foto aus der Person: `timeline.rs:267` und `records.rs:399` verlangen `bad = 0`. Das Foto muss bleiben, nur Vergleich und Titelbild lassen das Gesicht aus.
2. Ablehnen löst immer die Zuordnung (`records.rs:657`). „Nicht Mia“ bei einer unbenannten Gruppe würde diese auflösen. Gelöst werden darf nur, wenn das Gesicht bei Mia liegt.
3. Eine Ablehnung kann beim Abgleich verloren gehen: `merge.rs:156` stellt jede Zuordnung von Hand über neuere automatische Stände, und das Ablehnen setzt „von Hand“ zurück. Eine neuere Ablehnung muss gewinnen.
4. Mehrere Gesichter auf einmal ändern, in einem Schritt. Heute geht es nur einzeln.
5. Rückgängig braucht den genauen alten Stand jedes Gesichts.
6. Abfrage der Gesichter einer Person ohne die großen Vergleichswerte.
7. Das automatische Gruppieren fasst nur Gesichter ohne Person an. Gruppieren zwei Geräte gleichzeitig, entstehen doppelte Gruppen, die beim Abgleich zusammenzulegen sind.

**Antworten in Datenbefehlen**

| Antwort | Befehl | Rückgängig |
|---|---|---|
| Das ist Mia | `merge_people(Gruppe, Mia)` | `split_person` |
| Neuer Name | `rename_person(Gruppe)` | Name wieder leer |
| Kenne ich nicht | `set_person_ignored(true)` | `false` |
| Bilder ausgelassen | vorher in eine neue Gruppe verschieben, dort Mia ablehnen | alter Stand |
| Nicht Mia, beim Vorschlag | Ablehnung an der Gruppe (neu) | Ablehnung entfernen |
| Nicht Anna, auf ihrer Seite | Ablehnen je Gesicht | alter Stand |
| Die anderen stimmen | `Assign` mit „von Hand“ je Gesicht | alter Stand |
| Schlechtes Vergleichsbild | `SetBad` | `SetBad(false)` |

So kostet das Benennen einer Gruppe mit 400 Fotos einen Datensatz statt 400.

### 4.10 Reihenfolge und offene Entscheidungen

1. Datenschicht beheben, mit Tests für Punkt 1 bis 3.
2. „Personen“ im Menü in „Kontakte“ umbenennen und Rückgängig für bestehende Aktionen bauen.
3. „Wer ist das?“ und „Name“ mit künstlichen Daten bauen und Bedienung testen.
4. Menschen, Person, zweifelhafte Gesichter, Zusammenführen.
5. Suche und Bildinfo anschließen.
6. Modell einsetzen, sobald die Lizenz geklärt ist.

**Zu entscheiden**
- Geht Gesichtserkennung auch ohne Sicherung? Empfehlung: zuerst nur mit. Sonst brauchen wir einen zweiten Speicher und später einen Umzug.
- Runde oder quadratische Gesichter? Entwurf 1 „Ruhe“ zeigt runde in der Suche. Empfehlung: rund in Reihen und Listen, quadratisch im Raster.
