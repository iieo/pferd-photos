# Verschlüsselungsformat, Version 1

Diese Datei beschreibt, was `core/` schreibt und liest. Feste Testwerte stehen in
`core/tests/vectors/v1.json`. `scripts/verify_vectors.py` rechnet die meisten davon ohne unseren
Rust-Code nach. Änderungen brauchen eine neue Versionsnummer, sonst sind bestehende Bibliotheken
nicht mehr lesbar.

## Grundbausteine

| Zweck | Verfahren |
|---|---|
| Daten verschlüsseln | XChaCha20-Poly1305 |
| Schlüssel ableiten | HKDF-SHA256 |
| Passwort strecken | Argon2id |
| Album teilen | X-Wing (X25519 und ML-KEM-768) |
| Absender beweisen | Ed25519 |
| Exakte Duplikate finden | HMAC-SHA256 mit Kontoschlüssel |

`KDF(ikm, salt, label, kontext)` ist HKDF-SHA256 mit 32 Byte Ausgabe und
`info = "e2ee-photos/v1/" || label || 0x00 || kontext`.

Kontexte bestehen aus mehreren Teilen. Vor jedem Teil steht seine Länge als 8 Byte Big Endian.

## Kleine Pakete (Schlüssel, Metadaten)

```
Version (1) | Salt (32) | Bindung (32) | Chiffrat mit Tag (n + 16)
```

- Paketschlüssel: `KDF(schlüssel, salt, "seal/<zweck>/key", kontext)`
- Bindung: `KDF(schlüssel, salt, "seal/<zweck>/commit", kontext)`. Sie verhindert, dass ein Paket
  mit zwei verschiedenen Schlüsseln lesbar ist.
- Nonce: 24 Nullbytes. Das ist sicher, weil der Paketschlüssel durch das Salt einmalig ist.
- Zusatzdaten: das Versionsbyte.

## Dateien

```
"E2PH" | Version | App | Art | Blockgröße (log2) | Salt (32) | Bindung (32) | Blöcke
```

- App: 1 Photos, 2 Locker. Art: 1 Original, 2 Vorschau, 3 Bildschirmgröße, 4 kleines Video, 5 Beilage.
- Dateischlüssel und die ersten 8 Byte des Kopfs gehen in den Blockschlüssel ein:
  `KDF(dateischlüssel, salt, "stream/key", kopf[0..8])`, die Bindung mit `"stream/commit"`.
- Jeder Block hat 16 Byte Tag. Alle Blöcke außer dem letzten sind voll.
- Nonce: Blocknummer (8 Byte Big Endian), 15 Nullbytes, 1 Byte Endmarke (1 beim letzten Block).
- Wer nur einen Ausschnitt liest, etwa beim Spulen, muss die Länge aus den verschlüsselten
  Metadaten kennen. Sonst fällt eine gekürzte Datei erst am letzten Block auf.

## Konto

- Hauptschlüssel, Recovery Key und Identität sind jeweils 32 zufällige Byte.
- Das Passwort wird nach NFKC normalisiert und mit Argon2id gestreckt. Daraus entstehen zwei
  getrennte Schlüssel: `password/login` für den Server und `password/wrapping` für den Hauptschlüssel.
- Konto: 128 MiB, 4 Durchläufe. Link: 64 MiB, 3 Durchläufe. Schwächere Werte
  lehnt die App jeweils ab, auch wenn der Server sie vorgibt.
- `StorageRecord` darf neben den Fotos liegen. `PasswordSlot` darf dort nie liegen, weil sich das
  Passwort damit offline erraten ließe.

## Geteilte Links

- Das Geheimnis hat 32 Byte und steht hinter dem `#`.
- Mit Passwort entstehen die Schlüssel aus Geheimnis und gestrecktem Passwort zusammen.

## Ergänzungen

Die festen Testwerte dazu stehen in `core/tests/vectors/v1-extra.json`. Alles bis hierhin ist unverändert.

- Weitere Zwecke für kleine Pakete: `file-private`, `record`, `album-record`, `link-secret`,
  `link-label`, `recovery-key-for-contact`, `album-key-for-tv`. Welcher Schlüssel und welcher Kontext
  zu welchem Zweck gehört, steht in `datenmodell.md`.
- Weitere Unterschlüssel des Hauptschlüssels: `master/records` und `master/links`.
- Abgeleitete IDs sind gekürzte Ausgaben von `KDF`: Datensatz-ID (16 Byte, `"record-id"`) und
  Mitgliedsmarke (8 Byte, `"album-member"`).
- Recovery Key für die Vertrauensperson: Aufbau wie ein geteilter Albumschlüssel (Signatur, dann
  X-Wing-Paket). Die Signatur beginnt mit `e2ee-photos/v1/trusted-contact-signature` und einem
  Nullbyte, deshalb gilt keine der beiden Arten als die andere.
- Fernseher: X-Wing-Paket ohne Signatur. Die Prüfzahl sind 4 Gruppen zu 5 Ziffern, je Gruppe `i` die
  ersten 8 Byte von `SHA256("e2ee-photos/v1/tv-code" || 0x00 || i || identität)` modulo 100.000.
- Dateien fortsetzen: Ein Block wird nie zweimal verschlüsselt, wenn sein erstes Chiffrat das Gerät
  verlassen haben könnte. Geht ein Teil verloren, beginnt die Datei mit neuem Salt von vorn.

## Zustand des Eigentümers und geteilte Albumschlüssel

Testwerte: `core/tests/vectors/v1-state.json`.

- Zweck `album-state` für kleine Pakete: Zustand eines Albums, verschlüsselt mit `master/albums`.
- Kennzahl eines Albumschlüssels: die ersten 16 Byte von `KDF(albumschlüssel, "", "album-key/digest", album_id)`.
- Fingerabdruck einer Identität: `SHA256("e2ee-photos/v1/identity-fingerprint" || 0x00 || identität)`.
- Geteilter Albumschlüssel: `Nummer (8, Big Endian) | Signatur (64) | X-Wing-Paket`. Die Signatur beginnt mit
  `e2ee-photos/v1/album-share-signature` und einem Nullbyte. Die Nummer steht im Kontext und ist damit
  unterschrieben und an das Paket gebunden. Apps nutzen nur diese Form, die ältere ohne Nummer bleibt
  allein wegen der Testwerte in `v1.json`.

- Frühere Albumschlüssel stehen nur im Zustand des Eigentümers und nie in den Metadaten, die Mitglieder oder
  Besucher öffnen. Vor jeder neuen Person, jedem Link und jedem Fernseher wechselt der Schlüssel, ebenso nach
  dem Ende davon. Die Regeln stehen in `datenmodell.md`, Abschnitt „Wer neu dazukommt“.

## Verdeckte Teile eines Originals

Testwerte: `core/tests/vectors/v1-location.json`. Der Zweck und der Aufbau der Liste stehen in
`datenmodell.md`, Abschnitt „Ort“.

- Verdeckt wird mit ChaCha20 (RFC 8439, Umsetzung von RustCrypto): Schlüssel 32 zufällige Byte, Nonce 12
  Nullbytes, Startzähler 0. Die Position in der Datei ist die Position im Schlüsselstrom. Aufdecken ist
  dieselbe Rechnung.
- Der Schlüssel entsteht bei jedem Einlesen einer Datei neu und gilt nie für eine zweite. Bereiche überlappen
  nicht, also wird jede Stelle des Schlüsselstroms höchstens einmal benutzt. Dateien, bei denen ein Bereich
  hinter 256 GiB endet, gelten als unsicher. Dort wäre der Zähler am Ende.
- Der Schlüssel steht nur in `private.removed`. Mitglieder sehen an den Stellen Zufallswerte.
- Der Strom selbst ist nicht authentifiziert. Die Datei ist es durch das Dateiformat, die Liste durch das
  Paket `file-private`, und das Ergebnis wird mit der `content_id` aus `private` verglichen.
- Wird kein Original mehr gebraucht (Vorschauen, kleines Video, Gäste), steht dort null statt des Stroms.

## Fragen an die Kryptografie-Prüfung

Bisher hat kein Mensch mit entsprechender Ausbildung dieses Format geprüft.

1. **Verdeckte Teile:** Reicht ChaCha20 ohne Tag mit den drei Prüfungen oben? Ist „ein Schlüssel je Einlesen,
   Nonce null, Position gleich Dateiposition“ in Ordnung, auch wenn ein abgebrochener Upload mit neuem
   Schlüssel neu beginnt und der Server beide verschlüsselten Fassungen kennt?
2. **Was verraten verdeckte Teile?** Mitglieder sehen Lage und Länge, zum Beispiel, dass eine
   Telemetriespur bestimmter Größe existierte. Ist das vertretbar?
3. **Zurücksetzen auf einem neuen Gerät:** Der Server kann einem Gerät ohne Vorwissen einen
   einheitlich alten Stand geben. Nur wenn Teile nicht zusammenpassen oder fehlen, fällt das auf. Braucht es
   einen unterschriebenen Verlauf oder einen Vergleich zwischen Geräten?
4. **Zustand des Eigentümers:** Er ist symmetrisch verschlüsselt und nicht unterschrieben. Reicht es, dass nur
   der Eigentümer `master/albums` kennt?
5. **Mitglieder untereinander:** Alle kennen den Albumschlüssel. Ein Mitglied, das mit dem Server
   zusammenarbeitet, kann Albumnamen, Einträge und Kommentare im Namen anderer schreiben. Ist das so
   deutlich genug begrenzt?
6. **Kennzahlen:** 16 Byte für Albumschlüssel, 32 Byte für Identitäten. Reicht das, auch gegen jemanden, der
   viele Schlüssel erzeugen darf?
7. **Neuer Recovery Key:** Hauptschlüssel und Identität bleiben gleich. Wer den alten Key und einen früheren
   `StorageRecord` hat, öffnet das Konto weiterhin und kann sich beim Server ausweisen. Den `StorageRecord`
   gibt der Server jedem, der die E-Mail-Adresse kennt. Ein Server kann außerdem den alten Stand wieder
   ausgeben. Diese Version nimmt das in Kauf. Reicht das, oder muss der Hauptschlüssel mit wechseln?
8. **X-Wing:** Die Bibliothek `x-wing` ist laut Anbieter nie unabhängig geprüft worden, und der Standard ist
   noch ein Entwurf. Ist der Einsatz in Verbindung mit Ed25519 so vertretbar?

9. **Mitglied ohne neuen Schlüssel:** Ändert sich die Identität eines Mitglieds, bekommt der Server für diese
   Person 32 Zufallsbyte statt eines Pakets, und ihr Fingerabdruck im Zustand des Eigentümers wird null. Der
   Server erkennt daran, wer ausgelassen wurde. Ist das vertretbar?
10. **Zurückschreiben nach einer Sicherung:** `restore_album` setzt auf dem älteren Stand des Servers mit höherer
    `version` und neuem Schlüssel auf. Die Entscheidung trifft die Person. Reicht der Hinweis, dass auch ein
    bösartiger Server diese Lage herstellen kann?

## Offene Punkte

- Wer ein Foto bekommt, erfährt über `tz_offset_min` die Zeitzone der Aufnahme. Das ist ein grober Hinweis
  auf den Ort. Die Länge von `private` ist auf Vielfache von 1024 Byte aufgefüllt und nennt nur die ungefähre
  Größe. Bei Paketen aus älteren Versionen verrät sie noch, ob ein Ort hinterlegt ist.
- `x-wing` ist laut Anbieter nie unabhängig geprüft worden, und der Standard ist noch ein Entwurf.
  Das Versionsbyte erlaubt einen späteren Wechsel.
- Die Gegenprüfung in Python umfasst X-Wing, Ed25519, die Recovery-Wörter sowie `v1-state.json` und
  `v1-location.json` nicht.
- Vor dem ersten Einsatz mit echten Fotos anderer Personen braucht dieses Format eine externe Prüfung.
