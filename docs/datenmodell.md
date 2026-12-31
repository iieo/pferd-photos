# Datenmodell, Version 1

Was in den verschlüsselten Paketen steht und mit welchem Kontext sie verpackt sind. Verbindlich für `client/`, `wasm/`, `web/`, `ios/` und `android/`. Das Byteformat der Pakete steht in `krypto-format.md`, die Routen stehen in `schnittstelle.md`.

## Grundregeln

- Der Inhalt eines Pakets ist JSON in UTF-8, snake_case. Zeiten sind Unix-Millisekunden, IDs 32 Zeichen Hex, Binärwerte base64url ohne Padding.
- Jedes Objekt hat `v` (Zahl, zurzeit 1). Ist `v` größer als bekannt, wird das Objekt angezeigt, soweit es lesbar ist, aber nicht überschrieben.
- Unbekannte Felder bleiben beim Ändern erhalten. Felder ohne Wert fehlen, sie sind nicht `null`.
- Alles vom Server und von anderen Personen ist nicht vertrauenswürdig. Leser prüfen Länge und Wertebereich und verwerfen das einzelne Objekt, nicht den ganzen Abgleich.
- `{value, at}` ist ein Wert mit Zeitstempel. Beim Zusammenführen gewinnt das größere `at`, bei Gleichstand der Wert, dessen JSON-Text (Schlüssel sortiert) byteweise größer ist. Liegt `at` mehr als einen Tag in der Zukunft, zählt es als jetzt.

## Schlüssel eines Kontos

Alle entstehen aus dem Hauptschlüssel mit `KDF(hauptschlüssel, "", label, konto_id)`.

| Label | Wozu |
|---|---|
| `master/albums` | verpackt die eigenen Albumschlüssel und den Zustand eigener Alben |
| `master/storage` | verpackt die Dateischlüssel und den privaten Teil der Metadaten |
| `master/content-id` | exakte Duplikate |
| `master/local-database` | Datenbank auf dem Gerät |
| `master/records` | private Datensätze und deren IDs |
| `master/links` | Beschriftung und Geheimnis eigener Links |

## Kontexte je Zweck

Teile in Anführungszeichen sind ASCII-Text. IDs gehen als 16 rohe Byte ein, öffentliche Identitäten als ihre 1248 Byte.

| Feld in der Schnittstelle | Schlüssel | Zweck (`Purpose`) | Kontext |
|---|---|---|---|
| `password_slot.master_key` | Passwort | `MasterKeyByPassword` | konto_id |
| `storage_record.master_key_by_recovery` | Recovery Key | `MasterKeyByRecovery` | konto_id |
| `storage_record.recovery_key_by_master` | Hauptschlüssel | `RecoveryKeyByMaster` | konto_id |
| `storage_record.identity_by_master` | Hauptschlüssel | `IdentityByMaster` | konto_id |
| Datei `sealed_key` | `master/storage` | `FileKeyInStorage` | konto_id, datei_id |
| Datei `sealed_metadata` | Dateischlüssel | `Metadata` | "file", datei_id |
| Feld `private` in den Dateimetadaten | `master/storage` | `FilePrivate` | konto_id, datei_id |
| Eintrag `sealed_file_key` | Albumschlüssel | `FileKeyInAlbum` | album_id, datei_id |
| Album `sealed_key` | `master/albums` | `AlbumKey` | "own", konto_id, album_id |
| Album `shared_key` | X-Wing und Signatur | `AlbumKey` | "album-epoch", absender, empfänger, album_id, Nummer des Schlüssels (8 Byte Big Endian) |
| Album `sealed_metadata` | Albumschlüssel | `Metadata` | "album", album_id |
| Feld `owner_state` in den Albummetadaten | `master/albums` | `AlbumState` | konto_id, album_id |
| privater Datensatz `sealed` | `master/records` | `Record` | konto_id, datensatz_id |
| Albumdatensatz `sealed` | Albumschlüssel | `AlbumRecord` | album_id, datensatz_id, verfasser_id |
| Link `sealed_album_key` | Link | `AlbumKeyInLink` | link_id |
| Link `sealed_secret` | `master/links` | `LinkSecret` | konto_id, link_id |
| Link `sealed_label` | `master/links` | `LinkLabel` | konto_id, link_id |
| Gast `guest_key` | X-Wing | `AlbumKey` | "guest", link_id |
| Gast `sealed_metadata` | Dateischlüssel | `Metadata` | "guest-file", link_id, datei_id |
| `shared_recovery_key` | X-Wing und Signatur | `RecoveryKeyForContact` | "trusted", absender, empfänger, konto_id des Absenders |
| Fernseher `sealed_album_key` | X-Wing | `AlbumKeyForTv` | "tv", album_id |

Dateiinhalte nutzen `App::Photos` und die Arten `original` → `Original`, `thumbnail` → `Thumbnail`, `preview` → `Preview`, `video_small` → `VideoPreview`. Blockgröße 256 KiB für `original` und `video_small`, 64 KiB für die anderen. Leser nehmen jede erlaubte Blockgröße aus dem Kopf.

Der Verfasser ist an einen Albumdatensatz gebunden, damit der Server Kommentare niemand anderem zuschreiben kann. Gegen ein anderes Mitglied schützt das nicht, denn alle Mitglieder kennen den Albumschlüssel. Das prüft der Server.

## Datei

```json
{
  "v": 1,
  "name": "IMG_0042.HEIC",
  "mime": "image/heic",
  "media": "photo",
  "taken_at": 1767000000000,
  "tz_offset_min": 60,
  "width": 4032,
  "height": 3024,
  "duration_ms": 12500,
  "caption": "Am See",
  "camera": {"make": "Apple", "model": "iPhone 17", "lens": "…"},
  "tiny": "…",
  "blobs": {"original": 3482910, "thumbnail": 18231, "preview": 312000, "video_small": 9120000},
  "live": {"role": "photo", "file_id": "…"},
  "location_removed": true,
  "private": "…"
}
```

- Pflicht: `v`, `name`, `mime`, `media` (`photo` oder `video`), `taken_at`, `width`, `height`, `blobs.original`.
- `taken_at` ist der Zeitpunkt in UTC, `tz_offset_min` der Abstand der Ortszeit (minus 1080 bis 1080). Fehlt er, gilt die Zeitzone des Geräts. `width` und `height` gelten nach dem Drehen.
- `blobs` nennt die Klartextlänge je Blob. Nur mit ihr darf ein Ausschnitt gelesen werden (`Length::Trusted`). Fehlt ein Blob in `blobs`, wird er nur vollständig gelesen.
- `tiny` ist ein ThumbHash (höchstens 64 Byte).
- `live` verbindet Foto und kurzes Video eines Live Photos, beide verweisen aufeinander. In der Zeitleiste steht nur `role: "photo"`. Ist das Foto nicht vorhanden, erscheint das Video.
- Grenzen: `name` 255 Zeichen, `caption` 4000, Kamerafelder 100, Maße bis 1.000.000. `name` wird vor dem Speichern auf dem Gerät von Pfadzeichen befreit.

### Ort

**Der Ort wird nie geteilt.** Andere Mitglieder, Besucher von Links, Fernseher und Empfänger einer Vorschau bekommen ihn nicht. Der Server auch nicht, denn alles ist verschlüsselt.

1. Der Ort steht nur im Feld `private`. Das ist ein eigenes Paket mit dem Kontoschlüssel, das nur der Eigentümer öffnen kann. Mitglieder sehen, dass es ein solches Feld gibt, aber nicht den Inhalt.
2. Vor dem Verschlüsseln verdeckt der Client im Original jeden Teil, der einen Ort enthalten könnte. Die Dateilänge und alle Positionen bleiben gleich. Was der Eigentümer zum Zurückholen braucht, steht in `private.removed`.
3. Es gilt eine Erlaubnisliste. Teile, die der Parser nicht kennt, werden verdeckt. Ist der Aufbau selbst unbekannt oder beschädigt, bleibt die Datei unverändert und bekommt kein `location_removed`.

Zwei grobe Hinweise bleiben für alle sichtbar, die das Foto bekommen: `tz_offset_min` nennt die Zeitzone der Aufnahme, und die Länge von `private` nennt dessen ungefähre Größe. Der Text von `private` wird immer mit Leerzeichen auf ein Vielfaches von 1024 Byte aufgefüllt. Ein Ort oder eine kleine Bearbeitung fällt deshalb meist nicht auf, eine umfangreiche Bearbeitung schon. Pakete aus älteren Versionen sind ohne Bearbeitung nicht aufgefüllt. Sie bleiben lesbar und werden beim nächsten Ändern aufgefüllt.

```json
{
  "v": 1,
  "location": {"lat": 48.1, "lon": 11.5, "alt": 520.0, "place": "München"},
  "content_id": "…",
  "removed": "… (base64url, siehe unten)",
  "edit": {"data": "…", "original": "<datei_id>"}
}
```

- **`location_removed: true`** in den Dateimetadaten heißt: geprüft, und der Ort ist entfernt. Fehlt es, gilt die Datei als unsicher. Sie liegt dann nur in der Bibliothek des Eigentümers. Kein Album mit Mitgliedern, Links oder Fernsehern bekommt ihren Schlüssel. Beim Teilen meldet der Client sie einzeln.
- **Neue Prüfung alter Dateien:** Versteht eine neuere Version mehr Dateien, sieht sich das Gerät eigene Dateien ohne `location_removed` noch einmal an, höchstens 200 am Ende eines Upload-Laufs und jede nur einmal je Version (Tabelle `location_checks`). Es liest dafür Original und alle kleineren Fassungen vom Server. Welche es gibt, sagen die verschlüsselten Metadaten. Nennt der Server andere, bleibt die Datei privat. Ist in keiner etwas zu entfernen, setzt es `location_removed`, ohne etwas neu hochzuladen. Muss etwas heraus, bleibt die Datei privat: Dafür bräuchte sie ein neues Original mit neuem Dateischlüssel, denn der Server könnte das alte Original behalten haben, und mit dem bisherigen Schlüssel ließe es sich öffnen.
- **`edit`** (optional) steht bei bearbeiteten Fotos, damit sich die Bearbeitung später wieder öffnen lässt. Es steht in `private`, weil es verrät, was wo verdeckt wurde. `data` ist ein Text im eigenen Format der App mit eigener Versionsangabe, höchstens 16 KiB in UTF-8. Zu viel wird abgelehnt, nicht gekürzt. Vor dem Schreiben prüft der Client, dass danach auch der längste Name, die längste Bildunterschrift und der längste Ortsname noch passen. `original` ist die ID der unveränderten Datei. Sie fehlt, wenn das Original endgültig gelöscht ist. Das Gerät leert den Verweis gleich nach dem Löschen, sonst am Ende eines Upload-Laufs, aber nur, wenn es von der Löschung weiß. Ein nur unbekanntes Original kann noch unterwegs sein, die App bekommt solange keine ID. Fehlende oder beschädigte Angaben machen das Foto nicht unlesbar.
- Felder in `private`, die eine Version nicht kennt, behält sie beim Speichern. `v` bleibt deshalb 1.
- `content_id` wird über das unveränderte Original gebildet. Sie steht auch in `private`, weil der Eigentümer nur dort sicher sein kann, dass der Server sie nicht ausgetauscht hat. Beim Export wird das zurückgeholte Original damit verglichen. Weicht es ab, gibt es einen Fehler und keine Datei. Schon vor dem Hochladen prüft der Client Block für Block, dass sich das Original zurückholen lässt. Ohne `content_id` in `private` bietet er nie an, die Datei auf dem Gerät zu löschen.
- Vorschau, Bildschirmgröße und kleines Video entstehen in der App. Der Client prüft auch sie und setzt darin Verdecktes auf null. Versteht er sie nicht, lehnt er sie ab.
- Gäste behalten ihr Original selbst. In ihrer Datei wird deshalb genullt. Unsichere Dateien lehnt der Browser ab. Der Eigentümer prüft jede Gast-Datei beim Annehmen noch einmal. Bleibt etwas zu entfernen, kommt sie nur in seine Bibliothek und nicht ins Album.

**Verstanden werden** JPEG (auch mit MPF, Gain Map und Motion Photo), HEIC und HEIF, AVIF, PNG, GIF, WebP, TIFF und DNG, MP4 und QuickTime. **Unsicher** sind MKV, AVI, fragmentiertes MP4, Videos aus einzelnen JPEG-Bildern (MJPEG) und mit unbekanntem Codec, die meisten Raw-Formate, BMP, alles andere und beschädigte Dateien.

**Bleiben erhalten:** Bild und Ton, HDR samt Gain Map, Farbprofil, Drehung, Tiefenbild, räumliches Video, räumlicher Ton, Zeitlupe und die Kennung eines Live Photos mit dem Zeitpunkt des Standbilds. **Gehen in der geteilten Datei verloren:** Bildunterschriften und Titel in der Datei, Untertitelspuren und Herstellernotizen der Kamera bis auf einzelne Felder von Apple.

**Zusatzdaten im Videostrom (SEI):** Manche Kameras schreiben den Ort zwischen die komprimierten Bilder. Bekannt ist das von AVCHD-Kameras (Sony, Panasonic und Canon, Kennung `17ee8c60…`) und von Dashcam-Aufnahmen neuerer Tesla-Fahrzeuge. Der Client liest deshalb bei H.264 und HEVC diese Zusatzdaten am ersten Bild und an jedem Bild, an dem das Abspielen beginnen kann. Erlaubt sind die Kennungen der Encoder von Apple, x264 und x265, eine zweite von Apple (`0387f44e…`) nur mit genau einem Byte Inhalt, sowie Untertitel, HDR10+, Dolby und HDR Vivid. Steht dort etwas anderes von einem Hersteller, gilt die ganze Datei als unsicher. Herausgenommen wird es nicht.

**Grenze:** Nicht untersucht werden eingebrannte Schrift, der Text von Untertiteln im Videostrom, Zusatzdaten an Bildern dazwischen, in AV1 und in HEIC-Bildern sowie alles, was im Ton steckt.

#### Aufbau von `removed`

Zahlen haben 7 Bit je Byte, das niedrigste zuerst, und das oberste Bit sagt, dass noch ein Byte folgt. Eine Liste beginnt mit ihrer Länge. Bereiche stehen in aufsteigender Reihenfolge als Abstand zum Ende des vorigen und eigene Länge.

```
Version (1) | 0 oder 1 | Schlüssel (32, nur bei 1) | Korrekturen | Bereiche | Tabellen
```

- **Korrekturen:** Bereiche, danach hintereinander deren ursprüngliche Byte.
- **Bereiche:** wurden mit dem Schlüsselstrom verdeckt, siehe `krypto-format.md`.
- **Tabellen:** je Anfang des Films, Anfang und Länge einer Spur in den Bereichen. Der Leser deckt sie auf und findet darin die Positionen der ebenfalls verdeckten Abschnitte dieser Spur.

Höchstens 200 Korrekturen mit zusammen 8 KiB, 600 Bereiche und 32 Tabellen. Was mehr braucht, gilt als unsicher. Der Leser prüft Anzahl, Reihenfolge, Überlappung, Überlauf und Dateilänge, bevor er etwas anwendet. Die Suche liest höchstens 512 MiB und hat eine feste Zahl an Schritten.

### Ändern

`PATCH` ersetzt das ganze Paket. Das Gerät ändert nur die gewünschten Felder. Bei 409 holt es den neuen Stand, wendet dieselben Feldänderungen darauf an und schreibt erneut, höchstens fünfmal. Beim selben Feld gewinnt also die letzte Schreibende. Nur der Eigentümer ändert.

## Album

```json
{
  "v": 1,
  "name": "Sommer",
  "description": "…",
  "cover_file_id": "…",
  "sort": "oldest_first",
  "created_at": 1767000000000,
  "owner_identity": "…",
  "owner_state": "…"
}
```

- `name` 200 Zeichen, `description` 4000, `sort` ist `newest_first` (Standard) oder `oldest_first`.
- `owner_identity`: Fingerabdruck der Identität des Eigentümers. Gäste vergleichen ihn mit der Identität, die der Server nennt, bevor sie etwas für sie verschlüsseln. Im WASM macht das `album.checkOwner(…)`, der Fehler heißt `owner_mismatch`.
- `owner_state`: Zustand des Albums, den nur der Eigentümer öffnen und schreiben kann, siehe unten.
- Zusammenführen wie bei Dateien. Bei einem Konflikt während der Erneuerung beginnt sie mit frischem Stand und neuem Schlüssel von vorn.
- Nach einer Erneuerung schreibt das Gerät alle Links dieses Albums mit dem neuen Schlüssel neu (`PUT /v1/links/{id}`), Adresse und Passwort bleiben gleich. Fernseher müssen neu verbunden werden, deshalb zeigt immer nur ein Fernseher dasselbe Album. Auch jedes andere Gerät des Eigentümers, das den neuen Schlüssel zum ersten Mal sieht, schreibt die Links neu. So bleibt keiner kaputt, wenn das erste Gerät mittendrin ausfällt.

### Zustand des Eigentümers

**Wer einen Albumschlüssel bekommt, entscheidet nur dieser Zustand und nie eine Liste vom Server.**

```json
{
  "v": 1, "version": 12, "epoch": 3, "key": "…", "retired": ["…"],
  "members": {"<konto_id>": {"viewer": true, "identity": "…"}},
  "links": {"<link_id>": 1767000000000}, "televisions": {"<id>": 1767000000000},
  "old_keys": ["…"],
  "erase": ["<konto_id>"], "renew": false
}
```

- `version` zählt jede Änderung, `epoch` die Albumschlüssel ab 1. `key` und `retired` sind Kennzahlen des aktuellen und der früheren Schlüssel (`album-key/digest`).
- `members` nennt alle, die der Eigentümer selbst eingeladen hat, mit dem Fingerabdruck der Identität, für die der Schlüssel verschlüsselt wurde. Ein Eintrag wird geschrieben, bevor der Schlüssel das Gerät verlässt.
- `links` und `televisions` nennen alle, die den aktuellen Schlüssel über einen Link oder Fernseher haben, mit dem Ende in Millisekunden (`null` ohne Ablauf). Höchstens 100 Links je Album. Ist das Ende erreicht oder wird der Zugang beendet, erneuert der nächste Abgleich den Schlüssel. Weil das im Zustand steht, vergisst es kein Gerät, auch wenn der Server das Album zwischendurch nicht nennt.
- `old_keys`: frühere Schlüssel, höchstens 200. **Sie stehen nur hier**, also kommt nur der Eigentümer an sie.
- `erase` nennt entfernte Personen, deren Kommentare und Likes auch weg sollen. Bevor der Schlüssel erneuert wird, löscht das Gerät sie auf dem Server, auch nach einer Unterbrechung.
- `renew` heißt: Jemand wurde entfernt, kennt aber noch den aktuellen Schlüssel. Das nächste Gerät des Eigentümers erneuert ihn. Das gilt auch, wenn jemand selbst austritt oder der Server ein Mitglied nicht mehr nennt.
- Nennt der Server ein Mitglied, das hier fehlt, bekommt niemand einen neuen Schlüssel, und die App zeigt es an.
- Nennt der Server für ein Mitglied eine andere Identität, wird der Schlüssel ohne diese Person erneuert. Die anderen bekommen ihn. Ihr Fingerabdruck besteht dann aus Nullen, und der Server erhält für sie 32 Zufallsbyte, die nichts öffnen. Erst wenn der Eigentümer die neue Identität bestätigt, wird noch einmal erneuert, dann auch für sie. Ändert sich nur die E-Mail-Adresse, bleibt es beim normalen Ablauf.

### Wer neu dazukommt

Bevor eine Person, ein Link oder ein Fernseher den Schlüssel zum ersten Mal bekommt, entsteht ein neuer. In derselben Anfrage verpackt das Gerät alle Einträge neu, die im Album bleiben. Was früher entfernt oder beim Teilen ausgelassen wurde, öffnet sich damit nicht, auch wenn der Server es aufgehoben hat.

- **Wer schon dabei ist,** behält auf dem Gerät die Schlüssel, die er selbst bekommen hat, und nimmt sie über den Datensatz `album_state` auf neue Geräte mit. Er kann also weiter lesen, was er vorher lesen konnte.
- **Wer gerade offline ist,** bekommt den aktuellen Schlüssel beim nächsten Abgleich. Hat jemand inzwischen mehrere Erneuerungen verpasst, fehlen ihm die Schlüssel dazwischen.
- **Kommentare und Likes** verpackt ihr Verfasser beim nächsten Abgleich mit dem neuen Schlüssel neu. Solange er offline ist, sehen neue Mitglieder sie nicht. Dasselbe gilt für Fotos, die jemand mit dem alten Schlüssel hinzugefügt hat.

### Album in Wartestellung

Solange jemand den aktuellen Schlüssel kennt, der nichts Neues mehr sehen darf, verpackt kein Gerät etwas damit. Das gilt für Fotos, Kommentare, Likes, Name und Beschreibung, Links, neue Mitglieder und Fernseher. `AlbumInfo.hold` nennt den Grund:

- `RenewingKey`: `renew` ist gesetzt, ein Link oder Fernseher ist abgelaufen, jemand fehlt in der Liste des Servers oder die Identität eines Mitglieds hat sich geändert. Der nächste Abgleich erneuert den Schlüssel.
- Bei fremden Alben gilt dasselbe, wenn der Eigentümer einen anderen Schlüssel hat oder seine E-Mail-Adresse jetzt zu einem anderen Konto gehört. Dann ist `owner_changed` gesetzt, bis die Prüfnummer bestätigt ist.
- `UnexpectedMembers`: Der Server nennt Personen, die der Eigentümer nie eingeladen hat.
- `OlderState`: Der Server liefert einen älteren oder beschädigten Stand als den bekannten.

Fotos werden trotzdem gesichert, nur ohne Album. Der Wunsch bleibt als wartender Upload mit dem Fehler `album_on_hold` auf dem Gerät, Kommentare und Likes bleiben ungesendet. Beides holt der Abgleich nach, der das Album wieder freigibt. Löschungen brauchen keinen Schlüssel und gehen sofort hinaus.

**Nach einer Sicherung des Servers** ist `OlderState` der ehrliche Normalfall. `restore_album` schreibt dann den Stand dieses Geräts zurück: höhere `version`, neuer Schlüssel, Einträge so, wie der Server sie jetzt hat. Wer nach der Sicherung entfernt wurde, wird wieder entfernt. Wer danach dazukam, wird wieder eingeladen, außer die Identität hat sich geändert. Das geschieht nie von selbst, denn auch ein bösartiger Server könnte so tun. Nur ein Gerät, das den neueren Stand noch offen hat, kann das.

### Wann ein Album als geteilt gilt

Mit einem Mitglied, einem Link oder einem verbundenen Fernseher, egal auf welchem Gerät es angelegt wurde. Alle drei stehen im Zustand des Eigentümers. Bis der erste vollständige Abgleich durch ist, gilt jedes Album als geteilt.
- Der Text wird mit Leerzeichen auf ein Vielfaches von 1024 Byte aufgefüllt, damit die Länge nicht die Zahl der Mitglieder verrät.

## Private Datensätze

Jeder hat `v` und `kind`. Für alles, was es pro Ziel nur einmal gibt, ist die ID ableitbar, damit zwei Geräte denselben Datensatz treffen: die ersten 16 Byte von `KDF(master/records, "", "record-id", Kontext(kind, ziel))`. Sonst ist sie zufällig. Unbekannte `kind` bleiben unangetastet liegen. Kommt ein Datensatz vom Server, wird er immer mit dem bekannten zusammengeführt. Ein alter Stand unter höherer `revision` ändert also nichts, das Gerät schreibt den zusammengeführten zurück.

| `kind` | ID | Inhalt |
|---|---|---|
| `favorite` | Ziel Datei-ID | `{file_id, on: {value: bool, at}}` |
| `archive` | Ziel Datei-ID | wie `favorite` |
| `stack` | zufällig | `{members: {"<datei_id>": {value: bool, at}}, best: {value: "<datei_id>", at}, dissolved: {value: bool, at}, source: "similar"|"burst"|"manual"}` |
| `person` | zufällig, bei automatischen Gruppen Ziel `Datei-ID, Gesichts-ID` unter `face_group` | `{generation, name: {value, at}, state: {value: "visible"|"ignored", at}, cover: {value: {file_id, face_id}, at}, merged_into: {value: "<datensatz_id>"|null, at}, rejected: {"<personen_id>": {value: bool, at}}}` |
| `faces` | Ziel Datei-ID | siehe unten |
| `face_data` | Ziel `"face_data"` | `{generation}` |
| `auto_share` | Ziel Personen-ID | `{generation, person_id, album_id: {value, at}, enabled: {value: bool, at}, withdrawn: {"<datei_id>": {value: bool, at}}}` |
| `contact` | Ziel Konto-ID | `{account_id, pin: {value: {identity, email, accepted, verified}, at}}` |
| `album_state` | Ziel Album-ID | `{album_id, seen: {value: {epoch, version, digest, owner}, at}, keys: {"<epoch>": "…"}}`, `at` ist hier `version`, bei fremden Alben `epoch`. `keys` nur bei fremden Alben |
| `link` | Ziel Link-ID | `{link_id, album_id, revoked, revoked_at, done}` |
| `recovery_change` | Ziel eigene Konto-ID | `{open: {value: bool, at}}`, offen, solange nicht feststeht, welche Wörter gelten |
| `settings` | Ziel `"settings"` | `{values: {"<name>": {value, at}}}` |

Gesichter einer Datei:

```json
{
  "v": 1, "kind": "faces", "file_id": "…",
  "model": "name-und-version", "scanned_at": 1767000000000, "generation": 0,
  "faces": {
    "<gesicht_id>": {
      "box": [0.1, 0.2, 0.3, 0.4],
      "score": 0.98,
      "embedding": "… (float32, Little Endian)",
      "person": {"value": "<personen_id>"|null, "at": 0},
      "by_user": {"value": true, "at": 0},
      "cleared": {"value": true, "at": 0},
      "rejected": {"<personen_id>": {"value": true, "at": 0}},
      "bad": {"value": false, "at": 0}
    }
  }
}
```

`box` ist x, y, Breite, Höhe als Anteil des Bilds. `gesicht_id` sind die ersten 8 Byte von `SHA256(model || 0x00 || "x,y,b,h")` in Hex, die vier Zahlen in ganzen Tausendsteln. So finden zwei Geräte dieselbe ID.

Eine Gruppe ähnlicher Gesichter ist eine Person ohne Namen. Benennen ändert nur diesen einen Datensatz. `rejected` steht am Gesicht für „ist nicht Anna“ und an der Gruppe für einen abgelehnten Vorschlag. Lehnen alle Gesichter einer Gruppe dieselbe Person ab, gilt das auch für die Gruppe. Lässt jemand Gesichter aus, bekommt jedes eine eigene Gruppe. Die Automatik darf sie danach jederzeit neu zuordnen, nur nie zu einer abgelehnten Person. Andere Gesichter verlassen eine Gruppe nur gemeinsam. `bad` heißt nur, dass das Gesicht nicht zum Vergleichen taugt, das Foto bleibt bei der Person. `embedding` fehlt, wenn ein Foto sehr viele Gesichter hat (die kleinsten zuerst) oder wenn das Gesicht vom aktuellen Modell nicht mehr gefunden wurde.

Zusammenführen: Jedes `{value, at}` für sich. Karten (`members`, `rejected`, `withdrawn`, `values`) sind die Vereinigung ihrer Einträge. Andere Felder: größerer Wert nach der Regel für Gleichstand. Für `faces` gilt zusätzlich:

- Der Datensatz mit dem größeren `scanned_at` bestimmt, welche Gesichter es gibt, samt Kasten, `score` und `embedding`.
- Entscheidungen (`person`, `by_user`, `rejected`, `bad`, `cleared`) gehen auf das Gesicht mit derselben ID über, sonst auf das am selben Ort, jedes höchstens einmal. Derselbe Ort heißt: Die Kästen überdecken sich zu mehr als der Hälfte, oder zu mehr als einem Viertel und jeder enthält die Mitte des anderen. Das gilt auch zwischen zwei Modellen.
- Automatische Zuordnungen eines anderen Modells zählen nicht, wenn der neueste Durchlauf für das Gesicht schon einen Eintrag `person` hat. Ein Durchlauf mit einem neuen Modell löst automatische Zuordnungen zu Gruppen, über die noch niemand entschieden hat oder deren Name wieder gelöscht wurde.
- Ein Gesicht, das der neue Durchlauf nicht findet, bleibt ohne `embedding` erhalten, wenn ein Mensch es zugeordnet hat.
- `person` und `by_user` wechseln gemeinsam. Eine Zuordnung mit `by_user` schlägt jede automatische, sonst gilt die spätere.
- Nimmt ein Mensch ein Gesicht heraus, steht das in `cleared`. Eine Zuordnung zählt nicht, wenn `cleared` gleich alt oder jünger ist, oder wenn die Person in `rejected` steht. Nur eine spätere Zuordnung mit `by_user` hebt die Ablehnung wieder auf.

`generation` zählt, wie oft alle Gesichtsdaten gelöscht wurden, fehlend heißt 0. Löschen erhöht die Zahl in `face_data`. Jedes Gerät löscht danach alle `faces`, `person` und `auto_share` mit kleinerer Zahl, auch eigene noch nicht gesendete Änderungen und alles, was später noch ankommt, und schaltet die Gesichtersuche bei sich aus. Beim Zusammenführen gewinnt die größere Zahl ganz.

Wird eine Datei endgültig gelöscht oder ist eine fremde nicht mehr geteilt, löscht jedes Gerät auch ihren `faces`-Datensatz, sobald es alle Änderungen des Servers kennt.

Ein gelöschter Datensatz gewinnt gegen eine Änderung nur, wenn keine lokale Änderung offen ist. Favoriten und Archiv werden nicht gelöscht, sondern auf `false` gesetzt.

Liegt eine Datei in mehreren Stapeln, gilt der mit der kleinsten ID. Stapel mit weniger als zwei vorhandenen Dateien zählen als aufgelöst.

## Datensätze in Alben

```json
{"v": 1, "kind": "comment", "file_id": "…", "text": "Schön!", "at": 1767000000000, "edited_at": 1767000000000, "reply_to": "<datensatz_id>"}
{"v": 1, "kind": "like", "file_id": "…", "at": 1767000000000}
```

- Ohne `file_id` gilt der Kommentar dem Album. `text` hat 1 bis 4000 Zeichen und wird immer als reiner Text gezeigt.
- Die ID eines Likes ist abgeleitet: `KDF(master/records, "", "record-id", Kontext("like", album_id, datei_id))`. Mehrere Likes derselben Person zu derselben Datei zählen einmal. Zurücknehmen löscht den Datensatz.
- Nur der Verfasser ändert, deshalb gewinnt bei Konflikten das größere `edited_at`.

### Wann ein Gerät eine Albumänderung annimmt

- Eigene Alben: Der Zustand des Eigentümers muss sich öffnen lassen, zum Albumschlüssel passen und darf nicht älter sein als der bekannte.
- Fremde Alben: Die Nummer des Schlüssels ist mit unterschrieben. Eine kleinere Nummer oder dieselbe Nummer mit einem anderen Schlüssel wird abgelehnt.
- Der erste bekannte Eigentümer eines Albums bleibt es. Dieselbe Album-ID mit einem anderen wird immer abgelehnt und gemeldet, auch nach einer Löschung und auf neuen Geräten.
- Eine Änderung mit kleinerer `revision` oder `key_revision` als der bekannten wird abgelehnt. Nur nach `reset: true` darf der Server neu zählen, die beiden Regeln davor gelten weiter.
- Das Gerät merkt sich den Stand auch, wenn das Album gelöscht wird. Der Datensatz `album_state` bringt ihn auf andere Geräte und über eine neue Anmeldung hinweg. Kommt danach ein älterer Stand, wird er nicht übernommen und gemeldet. Ist der neuere noch auf dem Gerät, bleibt er sichtbar.
- Fehlen nach einer neuen Anmeldung Datensätze, die es geben müsste, meldet der Abgleich `is_history_missing`. Die App bittet dann, Prüfnummern vor dem Teilen neu zu vergleichen.
- Gelöschte eigene Dateien kommen nicht wieder, egal welches Gerät sie gelöscht hat, Datensätze nur mit einer höheren `revision`. Ausnahme ist ein neu aufgebauter Server, siehe „Gelöschtes kommt zurück“.

## Links

`sealed_label` enthält `{"v": 1, "label": "Für Oma"}`, `sealed_secret` enthält `{"v": 1, "secret": "…", "password": "…", "album_id": "…", "expires_at": 0, "allow_upload": true, "upload_limit": 0}`. Das Passwort steht dabei, damit der Link nach einer Schlüsselerneuerung weiter gilt und die Person es nachsehen kann. Beides kann nur der Eigentümer öffnen. Album, Ablauf und Erlaubnisse gelten so, wie sie hier stehen. Weichen die Angaben des Servers ab, bekommt der Link keinen neuen Schlüssel und wird als verändert gezeigt. Ein widerrufener Link bekommt nie wieder einen, dafür sorgt der Datensatz `link`.

Gast-Dateien haben dieselben Metadaten wie eine Datei, ohne `private` und `live`. Beim Annehmen lädt der Eigentümer das Original und die Vorschauen, prüft sie auf einen Ort, bildet `content_id` und verpackt Dateischlüssel und Metadaten neu. Der Dateiinhalt bleibt unverändert. In ein Album kommt die Datei nur, wenn der eigene Datensatz `link` dasselbe Album nennt wie der Server.

## Neuer Recovery Key

Ein neuer Recovery Key ersetzt `master_key_by_recovery` und `recovery_key_by_master`. Die Vertrauensperson wird im selben Schritt behalten, entfernt oder ersetzt, denn die bisherige hat ein Paket mit dem alten Key.

1. Das Gerät erzeugt den neuen Key und zeigt die Wörter. Gesendet wird noch nichts, der alte gilt weiter.
2. Erst wenn die Person bestätigt, dass die Wörter notiert sind, geht die Anfrage hinaus. Vorher steht in der Datenbank des Geräts, was gesendet wird.
3. Bricht die Verbindung ab, fragt das Gerät beim nächsten Start den Server, welcher Key gilt, und sagt es der App.
4. Vor dem Senden geht der Datensatz `recovery_change` hinaus. Meldet sich die Person in der Zwischenzeit neu an, weiß das Gerät nichts mehr von Schritt 2. Es meldet dann nach dem ersten Abgleich `CheckWords`, und die Person vergleicht ihre Wörter mit den gültigen.

Soll die Vertrauensperson bleiben, nennt die App die Person, die sie angezeigt hat. Nennt der Server eine andere, wird nichts gesendet. Auch die angezeigte Adresse kommt aus dem eigenen Kontakt und nicht vom Server.

Die Wörter werden immer nach dem aktuellen Stand des Servers angezeigt, weil ein anderes Gerät sie ersetzt haben kann. Das Gerät prüft vorher, dass sie den Hauptschlüssel wirklich öffnen.

**Grenze:** Hauptschlüssel und Identität bleiben gleich, und der Nachweis bei `/v1/recovery` hängt an der Identität. Wer den alten Key kennt und schon vorher einen `storage_record` geholt hat, öffnet das Konto weiterhin. Den Hauptschlüssel wechselt diese Version nicht.

## Fernseher

`public_key` ist eine öffentliche Identität (1248 Byte) aus einem Zufallswert, den nur der Fernseher kennt. Der Server könnte ihn austauschen. Deshalb zeigt der Fernseher neben dem Code eine Prüfzahl aus 20 Ziffern, die die App vor dem Senden ebenfalls zeigt. Im QR-Code des Fernsehers steht sie mit drin: `https://<server>/tv#<code>.<prüfzahl ohne Leerzeichen>`. Dann vergleicht die App selbst.

## Auf dem Gerät

Die Datenbank ist mit SQLCipher und `master/local-database` verschlüsselt. Vorschaubilder liegen so auf der Platte, wie sie vom Server kommen, also verschlüsselt. Die Datenbank lässt sich jederzeit löschen und durch einen vollständigen Abgleich neu aufbauen, nur noch nicht gesendete Änderungen und laufende Uploads gehen dabei verloren.

### Abgleich von vorn

Bei `reset: true` beginnt das Gerät ohne `cursor` neu. Bis alles angekommen ist, zeigt es den bisherigen Stand. Erst danach verschwindet, was der Server nicht mehr nennt. Noch nicht gesendete Änderungen und wartende Uploads bleiben erhalten. Fehlt danach ein großer Teil der eigenen Fotos oder Alben, ohne dass Löschungen dafür kamen, wird das nicht übernommen. Die Grenze liegt bei 500 Stück oder einem Viertel, wenn es mindestens drei sind oder alle. Alles bleibt sichtbar, `SyncSummary` nennt `missing_files` und `missing_albums`, und als gesichert gelten diese Fotos nicht mehr. Kommen sie wieder, ist nichts weiter zu tun. Sonst bestätigt die Person den Verlust (`forget_missing`), und die nächste Sicherung lädt hoch, was noch auf dem Gerät liegt. Fehlt weniger, verschwindet es ohne Rückfrage. Die Anzahl steht einmal in `lost_files` und `lost_albums`.

Fehlt nur das Original einer Datei, gilt das Foto nicht als vorhanden. Die nächste Sicherung lädt es unter einer neuen ID hoch. Der alte Eintrag bleibt mit seiner Vorschau stehen, bis die Person ihn löscht.

### Gelöschtes kommt zurück

Ein Betreiber kann mit `recover --with-deleted` auch Gelöschtes zurückholen. Meldet der Server `reset: true`, nimmt das Gerät deshalb auch endgültig gelöschte eigene Fotos wieder an und nennt ihre Anzahl einmal in `returned_files`. Ein bösartiger Server kann das ebenfalls auslösen. Es fällt dann durch die Meldung auf, und niemand anderes bekommt dadurch etwas:

- Aus geteilten Alben und Alben mit Links nimmt das Gerät diese Fotos heraus (Tabelle `returned_entries`), eigene Alben bekommen danach einen neuen Schlüssel. In Alben, die nur der Eigentümer sieht, bleiben sie.
- Ein Album, das auf diesem Gerät gelöscht wurde, bleibt erhalten, verliert aber alle Mitglieder und Links (Tabelle `returned_albums`, Anzahl in `returned_albums`).
- Erst wenn die Person ein Foto selbst wieder hinzufügt oder das Album neu teilt, sehen es andere.

Das leistet nur ein Gerät, das von der Löschung wusste. Meldet sich das Konto nach dem Wiederaufbau ausschließlich auf neuen Geräten an, stehen die Fotos wieder dort, wo sie vor dem Löschen waren.

### Neu anmelden auf demselben Gerät

Beendet der Server eine Sitzung (401), schließt die App sie mit `close` und löscht nichts. Jeder Weg ins Konto prüft danach die vorhandene Datenbank, aber erst, wenn der Server die Anmeldung angenommen hat. Vorher ändert sich nichts.

- **Weiter mit den alten Daten** geht es, wenn die Datenbank zu diesem Konto gehört, sich mit dessen Schlüssel öffnen lässt, vollständig lesbar ist und vom selben Server stammt. Seine Adresse steht als `server` in `meta`. Dann bleiben Kontakte, bekannte Schlüssel, widerrufene Links, Gelöschtes, Ungesendetes und wartende Uploads. Ein alter Stand fällt weiterhin auf.
- **Leer beginnt** das Gerät bei einem anderen Konto, einem anderen Server, einer beschädigten Datenbank und einer Datenbank ohne gemerkte Adresse. Ordner anderer Konten werden dabei gelöscht, samt ihrer Warteschlange. `kept_local_data` sagt der App, was gilt.
- **Der erste Abgleich** fragt mit dem alten `cursor`. So meldet ein neu aufgebauter Server `reset: true`, und das Gerät erkennt, was dort fehlt. Danach vergleicht es einmal den ganzen Bestand. Das gilt auch für `recover_from_storage`.
- **Teile, die das Betriebssystem noch sendet,** tragen den alten Token. Sie werden verworfen und neu gesendet.

Beim Start ohne Anmeldung (`resume`) wird eine beschädigte Datenbank gemeldet und nicht ersetzt. Nur `sign_out` und `delete_account` löschen alles.

### Platz auf dem Gerät freigeben

`safe_to_remove_local_ids` nennt ein Foto nur, wenn alles, was dazugehört, vollständig auf dem Server liegt: beide Hälften eines Live Photos, alle Aufnahmen einer Serie und alle Dateien, deren Name auf dem Gerät vor einem `#` gleich ist (`<foto>#original`, `<foto>#video`). Vollständig heißt: Der Server hat das Original in ausreichender Größe, die Datei ist lesbar, nicht im Papierkorb, nach einem Neuabgleich bestätigt, und es wartet kein Upload dazu. Was nie eingereiht wurde, weiß nur die App.

Nach zwei Neustarts in einem Durchgang bricht der Abgleich mit einem Fehler ab.

### Wartende Uploads

Zu jedem Upload stehen Dateikopf, Ortskorrekturen und je 256 KiB eine Prüfsumme in der Datenbank. Damit lässt sich jeder Teil jederzeit gleich noch einmal verschlüsseln. Hat sich die Quelldatei geändert, passt die Prüfsumme nicht und der Upload bricht ab: Mit demselben Schlüssel und derselben Blocknummer darf nie ein anderer Inhalt verschlüsselt werden.

Pfade innerhalb des Datenordners der App stehen relativ zu ihm in der Datenbank, denn iOS kann den Ordner bei jedem Update verschieben. Ein relativer Pfad, der hinausführt, wird abgelehnt. Quellen außerhalb bleiben absolut. Ist so ein Original weg, bekommt der Upload den Zustand `SourceMissing`. Die App stellt dieselbe Datei mit `replace_upload_source` neu bereit, die Datei-ID und schon gesendete Teile bleiben erhalten.

Hat ein Album keinen Platz mehr, gilt das Foto als gesichert und fertig. Es wird nicht noch einmal versucht. Das Album ist danach als voll gemerkt (Tabelle `full_albums`), bis etwas herausgenommen wird oder ein späteres Foto Platz findet. Bei `POST …/entries` erkennt der Client den Fall an `reason: "album_full"` in der Antwort 409.

Weist der Server Kommentare und Likes eines Albums mit 413 zurück, bleiben sie ungesendet auf dem Gerät. Löschungen gehen weiter hinaus, andere Alben auch, und jeder Abgleich versucht es einmal neu.

Alle Anfragen eines Uploads werden bis zu viermal gesendet: nach 429 mit der genannten Wartezeit, nach 408, 502, 503, 504 und abgebrochener Verbindung mit wachsendem Abstand. Ausnahme ist `POST /v1/uploads`: Es würde doppelt Speicher belegen und wird nur wiederholt, wenn der Server es sicher nicht ausgeführt hat. Danach wartet nur diese Datei, erst etwa 30 Sekunden, höchstens eine Stunde. Nennt der Server mehr als 30 Sekunden, pausieren alle Uploads so lange. Steht in der Antwort `scope: "item"`, wartet nur diese Datei.
