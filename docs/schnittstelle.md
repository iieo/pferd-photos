# Schnittstelle zwischen Server und Apps, Version 1

Verbindlich für `server/`, `client/`, `ios/`, `android/` und `web/`. Wer hier etwas ändern muss, ändert zuerst diese Datei und meldet es.

## Grundregeln

- Alles unter `/v1`, JSON in snake_case. Binärwerte sind base64url ohne Padding, Zeiten sind Unix-Millisekunden, IDs sind 32 Zeichen Hex (16 zufällige Byte). IDs für Dateien, Alben, Datensätze und Links erzeugt das Gerät.
- Anmeldung mit `Authorization: Bearer <token>`. Der Server speichert nur SHA-256 des Tokens.
- Fehler: `{"error":{"code":"not_found","message":"…"}}`. Codes: `invalid_request` 400, `unauthorized` 401, `recent_login_required` 403, `forbidden` 403, `not_found` 404, `conflict` 409, `quota_exceeded` 413, `rate_limited` 429 mit `Retry-After` und `scope`, `internal` 500, `unavailable` 503 mit `Retry-After`, `unavailable` 408 bei Stillstand. Bei `invalid_request` kann zusätzlich `reason` stehen: `wrong_code` (E-Mail-Code falsch, abgelaufen oder aufgebraucht) oder `wrong_invite` (Einladung falsch, abgelaufen oder für eine andere Adresse). Ein unbekannter `reason` gilt wie keiner. Fremde Objekte ergeben `not_found`, nie `forbidden`.
- Wiederholte gleiche Anfragen sind unschädlich (IDs kommen vom Gerät).
- Listen: höchstens 500 Einträge pro Anfrage.
- Der Server kann keinen Inhalt lesen. Alles mit `sealed_` ist für ihn ein undurchsichtiger Wert mit Größengrenze (Schlüssel 4 KiB, Metadaten 64 KiB, Datensätze 256 KiB).

## Server

`GET /v1/server` → `{name, version, api: 1, registration: "open"|"invite"|"closed", sso: bool, source_url, imprint_url, privacy_url, max_file_bytes}`

`GET /healthz` → 200, wenn Datenbank und Speicher erreichbar sind.

## Konto

| Route | Inhalt |
|---|---|
| `POST /v1/accounts/verify-email` | `{email, purpose: "register"}` → 202. Schickt einen 6-stelligen Code, 10 Minuten gültig, 5 Versuche. Die Antwort ist immer gleich. |
| `POST /v1/accounts` | `{email, code, invite?, account_id, password_slot, storage_record, login_key, device_name}` → `{token, account_id}` |
| `POST /v1/login/start` | `{email}` → `{salt, memory_kib, iterations}`. Unbekannte Adressen bekommen feste, daraus abgeleitete Scheinwerte. |
| `POST /v1/login` | `{email, login_key, device_name}` → `{token, account_id, password_slot, storage_record}` oder `{second_factor: {challenge_id, options}}` |
| `POST /v1/login/passkey` | `{challenge_id, credential}` → wie Anmeldung |
| `POST /v1/session/confirm` | `{login_key}` (und Passkey, falls eingerichtet) → 204. Macht die Sitzung für 10 Minuten „frisch“. |
| `GET /v1/sessions`, `DELETE /v1/sessions/{id}`, `POST /v1/logout` | Geräte ansehen und abmelden |
| `GET /v1/account` | `{account_id, email, used_bytes, quota_bytes, storage_record, password_slot, passkeys, trusted_contact}` |
| `PUT /v1/account/password` | frisch: `{password_slot, login_key}`. Meldet alle anderen Geräte ab. |
| `DELETE /v1/account` | frisch: löscht alles |
| `POST /v1/account/passkeys/start`, `POST /v1/account/passkeys`, `DELETE /v1/account/passkeys/{id}` | frisch: Passkey verwalten |
| `POST /v1/recovery/start` | `{email}` → `{challenge, account_id, storage_record}`. Unbekannt: Scheinwerte in gleicher Form. |
| `POST /v1/recovery/finish` | `{challenge, signature, password_slot, login_key, device_name}` → `{token, account_id}`. Entfernt Passkeys, meldet alle Geräte ab. |
| `GET /v1/sso/start`, `GET /v1/sso/callback`, `POST /v1/sso/finish` | OpenID Connect mit PKCE. Ersetzt nur den Nachweis der Person. Danach fragt die App nach Passwort oder Recovery Key, um den Hauptschlüssel zu öffnen. |

`login_key` ist der abgeleitete Wert aus `core`, nie das Passwort. Der Server speichert ihn mit Argon2id gehasht.

## Hochladen

1. `POST /v1/uploads` `{size}` → `{upload_id, part_size}` (Teile von 8 MiB). Prüft Kontingent.
2. `PUT /v1/uploads/{id}/parts/{n}` roher Inhalt, `n` ab 0, Kopfzeile `X-Content-SHA256` in Hex. Wiederholbar.
3. `GET /v1/uploads/{id}` → `{size, part_size, parts: [n]}` zum Fortsetzen.
4. `POST /v1/uploads/{id}/complete` → 204. Unfertige Uploads verfallen nach 7 Tagen.

## Dateien

Ein Blob ist einer der Typen `original`, `thumbnail`, `preview`, `video_small`.

| Route | Inhalt |
|---|---|
| `PUT /v1/files/{id}` | `{content_id, sealed_key, sealed_metadata, blobs: [{kind, upload_id}], album_entries: [{album_id, key_revision, sealed_file_key}]}` → Datei. Gibt es `content_id` schon außerhalb des Papierkorbs: 409 mit `existing_file_id`. |
| `PATCH /v1/files/{id}` | `{revision, sealed_metadata}` → neue `revision`; bei veralteter Nummer 409 |
| `PUT /v1/files/{id}/blobs/{kind}` | `{upload_id}`, z. B. das später erzeugte kleine Video |
| `GET /v1/files/{id}/blobs/{kind}` | verschlüsselter Inhalt, unterstützt `Range`. Zugriff für Eigentümer und Mitglieder eines Albums mit dieser Datei. |
| `POST /v1/files/trash`, `POST /v1/files/restore` | `{ids}` |
| `POST /v1/files/delete` | frisch: `{ids}`, nur aus dem Papierkorb. Nach 30 Tagen löscht der Server selbst. |

`sealed_key`: Dateischlüssel, verpackt mit `storage_key`. `sealed_metadata`: verpackt mit dem Dateischlüssel. `sealed_file_key`: Dateischlüssel, verpackt mit dem Albumschlüssel.

## Alben

| Route | Inhalt |
|---|---|
| `PUT /v1/albums/{id}` | `{sealed_key, sealed_metadata, revision?}` anlegen oder ändern (Eigentümer, ändern nur mit aktueller `revision`) |
| `DELETE /v1/albums/{id}` | Eigentümer. Dateien bleiben in der Mediathek. |
| `POST /v1/albums/{id}/entries` | `{key_revision, entries: [{file_id, sealed_file_key}]}` nur eigene Dateien; Eigentümer und `contributor` |
| `POST /v1/albums/{id}/entries/remove` | `{file_ids}`; Mitglieder nur eigene, Eigentümer alle |
| `POST /v1/people/lookup` | `{email}` → `{account_id, public_identity}` oder 404. Streng begrenzt. |
| `PUT /v1/albums/{id}/members/{account_id}` | `{key_revision, role: "viewer"|"contributor", shared_key}` Eigentümer |
| `DELETE /v1/albums/{id}/members/{account_id}` | Eigentümer oder man selbst. Danach erneuert das Gerät des Eigentümers den Albumschlüssel. |
| `POST /v1/albums/{id}/rekey` | `{revision, sealed_key, sealed_metadata, members: [{account_id, shared_key}], entries: [{file_id, sealed_file_key}]}` atomar und vollständig |

## Datensätze

Private Dinge wie Favoriten, Archiv, Personen, Gesichter, Stapel und Einstellungen sind verschlüsselte Datensätze. Der Server kennt nur ID und Größe, nicht die Art. Kommentare und Likes sind Datensätze in einem Album, dort kennt er zusätzlich den Verfasser.

| Route | Inhalt |
|---|---|
| `POST /v1/records` | `{records: [{id, revision, sealed, deleted?}]}` → `{results: [{id, revision}|{id, conflict: true, current}]}` |
| `POST /v1/albums/{id}/records` | gleich, alle Mitglieder; ändern nur der Verfasser, löschen auch der Eigentümer |

Bei Konflikt führt das Gerät zusammen und schreibt erneut.

## Abgleich

`GET /v1/changes?after={cursor}&limit=500` → `{changes: […], cursor, more, reset}`. Ein Cursor pro Konto, streng steigend, ohne Lücken bei gleichzeitigen Schreibvorgängen. Jede Änderung ist der aktuelle Stand eines Objekts:

- `{type: "file", id, owner_id, revision, content_id?, sealed_key?, sealed_metadata, blobs: [{kind, size}], created_at, trashed_at?}` oder `{type: "file", id, deleted: true}`
- `{type: "album", id, owner_id, role, revision, sealed_key? (Eigentümer), shared_key? (Mitglied), sealed_metadata, owner_public_identity, members: [{account_id, email, role, public_identity}]}` oder `deleted: true`
- `{type: "entry", album_id, file_id, sealed_file_key, added_at}` oder `deleted: true`
- `{type: "record", id, album_id?, author_id?, revision, sealed}` oder `deleted: true`

Wer neu in ein Album kommt, erhält alle Einträge, Dateien und Datensätze davon als neue Änderungen. `GET /v1/changes/wait?after=` wartet bis zu 30 Sekunden auf Neues.

## Geteilte Links

Link: `https://<server>/s/{link_id}#{geheimnis}`. Das Geheimnis geht nie an den Server.

| Route | Inhalt |
|---|---|
| `PUT /v1/links/{id}` | `{album_id, sealed_label, sealed_secret, sealed_album_key, password: {salt, memory_kib, iterations}?, access_key, expires_at?, allow_upload, upload_limit?}`, nur Eigentümer. `sealed_label` und `sealed_secret` sind mit einem eigenen Schlüssel des Kontos verpackt, damit der Link später erneut kopiert werden kann. |
| `GET /v1/links`, `DELETE /v1/links/{id}` | ansehen mit `views`, widerrufen |
| `GET /v1/public/links/{id}` | `{password?, requires_access: true}` |
| `POST /v1/public/links/{id}/open` | `{access_key}` → `{token (1 Stunde), sealed_album_key, allow_upload, upload?, owner_public_identity}`; zählt einen Aufruf |
| `GET /v1/public/album` | Link-Token: `{sealed_metadata, entries: [{file_id, sealed_file_key, sealed_metadata, blobs}], next?}` |
| `GET /v1/public/files/{id}/blobs/{kind}` | Link-Token, mit `Range` |
| `POST /v1/public/uploads …`, `POST /v1/public/inbox` | Gast-Uploads mit `{guest_key, sealed_metadata, blobs}` und Grenzen pro Link |
| `GET /v1/inbox?after=`, `POST /v1/inbox/{id}/accept`, `DELETE /v1/inbox/{id}` | Freigabe durch den Eigentümer. `accept` enthält dieselben Felder wie eine neue Datei. |

`access_key` ist ein aus `LinkKeys` abgeleiteter Nachweis. Ohne richtiges Geheimnis (und Passwort) gibt der Server nichts heraus.

## Vertrauensperson

`PUT /v1/trusted-contact` frisch: `{account_id, wait_days (7 bis 60), shared_recovery_key, master_key_by_recovery}`. Gewechselt und entfernt wird sie über `PUT /v1/account/recovery`. Die Vertrauensperson: `GET /v1/trusted-for`, `POST /v1/trusted-for/{id}/request`, `POST /v1/trusted-for/{id}/claim` → `{shared_recovery_key, storage_record}` erst nach der Wartezeit. Der Eigentümer lehnt mit `POST /v1/trusted-contact/reject` ab und wird per E-Mail benachrichtigt.

## Fernseher

Der Fernseher öffnet `/tv`, erzeugt ein flüchtiges Schlüsselpaar und ruft `POST /v1/tv` `{public_key}` → `{code, tv_token}` auf. Die App liest `GET /v1/tv/{code}` und schickt mit `PUT /v1/tv/{code}` `{album_id, sealed_album_key}`. Der Fernseher fragt `GET /v1/tv/session` ab. Gilt höchstens 12 Stunden, `DELETE /v1/tv/{code}` beendet. Danach nutzt er die öffentlichen Album-Routen mit `tv_token`.

## Ablage im Speicher

Alles, was zur Wiederherstellung nötig ist, liegt zusätzlich im Speicher. Reihenfolge beim Schreiben: erst Speicher, dann Datenbank.

```
accounts/<konto>/account.json                    account_id und storage_record, NIE password_slot, E-Mail oder login_key
accounts/<konto>/files/<datei>/<art>-<blob_id>   verschlüsselter Inhalt
accounts/<konto>/files/<datei>/file.json         Beilage: sealed_key, sealed_metadata, content_id, blobs, revision, trashed_at
accounts/<konto>/albums/<album>/album.json       sealed_key, sealed_metadata, revision, Mitglieder mit shared_key
accounts/<konto>/albums/<album>/entries/<datei>.json
accounts/<konto>/albums/<album>/records/<id>.json
accounts/<konto>/records/<id>.json
```

`server recover` liest das in eine leere Datenbank ein. Konten sind danach gesperrt, bis jemand mit `POST /v1/recovery/claim/start` `{account_id}` und `POST /v1/recovery/claim/finish` `{challenge, signature, email, code, password_slot, login_key, device_name}` den Recovery Key nachweist. Die App zeigt die `account_id` als Kontonummer zusammen mit den Wörtern des Recovery Keys an, weil der Server nach dem Verlust der Datenbank keine E-Mail-Adresse mehr kennt. Links, Sitzungen und Passkeys kommen nicht zurück.

## Genaue JSON-Formen

Ergänzung vom Client-Agent. Der Inhalt der verschlüsselten Felder und alle Kontexte stehen in `datenmodell.md`.

- `password_slot`: `{salt, memory_kib, iterations, master_key}`
- `storage_record`: `{account_id, master_key_by_recovery, recovery_key_by_master, identity_by_master, public_identity}`
- `POST /v1/recovery/start`: `challenge` sind 32 Byte. Signiert wird mit `Identity::prove_recovery(server, challenge)`. `server` ist der Host der öffentlichen Adresse in Kleinbuchstaben, mit `:port`, wenn der Port nicht der Standard ist (`photos.example.org`, `localhost:8080`). Das gilt auch für `/v1/recovery/claim/*`.
- `GET /v1/sessions`: `{sessions: [{id, device_name, created_at, last_used_at, current}]}`
- `GET /v1/account`: `passkeys: [{id, name, created_at}]`, `trusted_contact: {account_id, email, wait_days, requested_at?, available_at?, claimed_at?}`
- `POST /v1/session/confirm` bei eingerichtetem Passkey: Antwort 200 mit `{second_factor: {challenge_id, options}}`, danach noch einmal mit `{challenge_id, credential}` → 204.
- `POST /v1/public/links/{id}/open` enthält zusätzlich `album_id`, ebenso `GET /v1/tv/session`: `{album_id, sealed_album_key}` oder `{}`, solange nichts gesendet wurde. Ohne `album_id` lassen sich die Kontexte nicht bilden.
- `GET /v1/tv/{code}`: `{public_key}`
- `GET /v1/links`: `{links: [{id, album_id, sealed_label, sealed_secret, has_password, expires_at?, allow_upload, upload_limit?, views, created_at}]}`. `PUT /v1/links/{id}` auf einen eigenen vorhandenen Link ersetzt Schlüssel und Einstellungen, `views` bleibt.
- `upload` bei `open` gibt es nur mit `allow_upload`: `{items_left, bytes_left, max_file_bytes}`. `items_left` zählt Fotos und Videos, `bytes_left` ist der Platz, den dieser Link noch hat, und `max_file_bytes` gilt pro Datei. Trotzdem kann ein Upload `quota_exceeded` ergeben, wenn das Konto voll ist. Wie viel dort noch frei ist, erfahren Besucher nicht.
- `POST /v1/public/inbox`: `{id, guest_key, sealed_metadata, blobs: [{kind, upload_id}]}`, `id` erzeugt der Gast, sie wird später die Datei-ID.
- `GET /v1/inbox?after={next}`: `{items: [{id, link_id, album_id, guest_key, sealed_metadata, blobs: [{kind, size}], created_at}], next?}`, höchstens 500 pro Seite, die ältesten zuerst. `next` ist undurchsichtiger Text und fehlt auf der letzten Seite. Ohne `after` beginnt es von vorn, ein ungültiger Wert ergibt 400. `GET /v1/inbox/{id}/blobs/{kind}` für den Eigentümer mit `Range`.
- `POST /v1/inbox/{id}/accept`: `{content_id, sealed_key, sealed_metadata, album_entries}`, die Blobs übernimmt der Server.
- `GET /v1/trusted-for`: `{accounts: [{account_id, email, public_identity, wait_days, requested_at?, available_at?}]}`

## Verhalten des Servers im Einzelnen

Ergänzung vom Server-Agent. Alles hier ist so gebaut und getestet.

### Albumschlüssel und `key_revision`

- `key_revision` ist die Album-`revision`, mit der der aktuelle Albumschlüssel kam. Sie steht im Albumobjekt aus `/v1/changes` und in der Antwort `{revision, key_revision}` von `PUT /v1/albums/{id}` und `rekey`.
- Pflicht in `entries` (neben der Liste), in jedem Element von `album_entries` und in `PUT …/members/{account_id}`. Freiwillig in `PUT /v1/links/{id}` und `PUT /v1/tv/{code}`. Passt sie nicht mehr, kommt 409 `conflict`. Das Gerät verpackt dann mit dem neuen Schlüssel und versucht es erneut.
- `rekey` braucht genau die Mitglieder und Einträge, die der Eigentümer sieht, sonst 409. Einträge, deren Datei ein anderes Mitglied im Papierkorb hat, sieht er nicht. Sie behalten den alten Schlüssel. Nach dem Wiederherstellen kann sie nur der Eigentümer lesen, denn nur er hat die alten Schlüssel (`old_keys`). Für die anderen Mitglieder bleibt das Foto unlesbar, bis der Eintrag mit dem neuen Albumschlüssel noch einmal geschickt wird. Fernseher werden abgemeldet. Für `rekey` gilt statt 500 eine Grenze von 150.000 Einträgen und 32 MiB.
- Verlässt jemand ein Album, verlassen es auch dessen Dateien.

### Konflikte

Bei 409 stehen Zusatzangaben im Fehlerobjekt: `{"error": {"code": "conflict", "message": "…", "existing_file_id"?, "current"?}}`. `current` hat dieselbe Form und dieselben Felder, die dieses Konto über `/v1/changes` bekommt. Bei Datensätzen steht `current` im jeweiligen Ergebnis.

### Grenzen

Höchstens 5.000 Alben und 1.000 Links pro Konto, 200 Mitglieder und 100.000 Einträge pro Album, sonst 409. Schreibende Anfragen laufen pro Konto höchstens zu sechst gleichzeitig, weitere warten. Eine Anfrage, die zu lange auf eine andere warten müsste, bekommt 429 und darf wiederholt werden. 503 heißt, dass die Datenbank gerade nicht antwortet, zum Beispiel bei einem Neustart. Auch das darf wiederholt werden.

### Zu viele Anfragen

Jede Antwort mit 429 nennt in `error.scope`, was warten muss:

| `scope` | Bedeutung |
|---|---|
| `account` | Alles in diesem Konto wartet, denn eine Grenze des Kontos ist erreicht oder der Server ausgelastet. |
| `address` | Alles von diesem Gerät wartet, denn die Grenze gilt für die Netzadresse. |
| `item` | Nur diese eine Sache wartet: ein Objekt, an dem gerade eine andere Anfrage arbeitet, oder eine einzelne Funktion wie die Suche nach Personen, das Bestätigen des Passworts, der Fernseher-Code und die Vertrauensperson. Der Rest darf weiterlaufen. |

Ohne Konto, also bei Anmeldung, Wiederherstellung, Links und Fernsehern, steht dort immer `address`. So verrät der Wert nicht, ob es ein Konto oder einen Link gibt. Unbekannte und fehlende Werte zählen wie `account`.

### Abgleich

- `cursor` ist undurchsichtiger Text. Ohne `after` beginnt der Abgleich von vorn.
- `reset: true` heißt: bisherigen Stand verwerfen, es folgt alles von Anfang an. Das kommt beim ersten Abruf, nach einer neu aufgebauten Datenbank und bei ungültigem Cursor. Mit dem dabei gelieferten Cursor kommt es nicht noch einmal.
- `GET /v1/changes/wait` antwortet in derselben Form, nach 30 Sekunden auch mit leerer Liste. Höchstens 16 gleichzeitig pro Konto.
- `more: true` kann auch bei weniger als `limit` Einträgen stehen, weil eine Antwort etwa 8 MiB groß wird.
- Was ein Konto nicht mehr sehen darf, erscheint als `deleted: true`. Liegt eine geteilte Datei im Papierkorb ihres Eigentümers, gilt das für alle anderen, auch für ihre Einträge. Nur der Eigentümer sieht `trashed_at`.
- Alben enthalten zusätzlich `owner_email`. E-Mail-Adressen fehlen bei Personen, die ihr Konto nach einer Wiederherstellung noch nicht übernommen haben.
- Gelöschte Datensätze haben `revision`. Wer sie neu anlegt, gibt diese an. Neue Datensätze beginnen mit `revision: 0`.

### Konto

- `verify-email` kennt `purpose: "register"` und `"claim"`. `POST /v1/recovery/claim/finish` braucht den `code` aus `"claim"`, sonst könnte jemand eine fremde Adresse übernehmen. Ohne Mailversand gibt der Betreiber Codes mit `server register-code` und `server claim-code` aus. Sie gelten ebenfalls 10 Minuten und 5 Versuche.
- `password_slot` muss 131072 KiB und 4 Durchläufe haben (`KdfParams::ACCOUNT`), sonst 400. Andere Werte würden verraten, welche Adressen registriert sind.
- `claim/start` antwortet wie `recovery/start` mit `{challenge, account_id, storage_record}`.
- Eine Anmeldung mit Passwort und die Wiederherstellung sind sofort 10 Minuten frisch, eine Anmeldung mit SSO nicht.
- `options` bei Passkeys ist `{publicKey: …}` in der JSON-Form von WebAuthn. Anlegen: `start` → `{challenge_id, options}`, danach `{challenge_id, name, credential}` → `{id, name, created_at}`. Passkeys brauchen einen Server mit Domain.
- `session/confirm` mit falschem Passwort ergibt 403 `forbidden`, nicht 401, denn die Sitzung bleibt gültig.
- `quota_bytes` ist `null`, wenn es keine Grenze gibt. `used_bytes` enthält auch Metadaten und Datensätze, laufende Uploads und den Gast-Eingang.
- Sitzungen enden nach 180 Tagen ohne Nutzung.

### Neuer Recovery Key

`PUT /v1/account/recovery` frisch: `{master_key_by_recovery, recovery_key_by_master, previous_master_key_by_recovery, trusted_contact: null | {account_id, wait_days, shared_recovery_key}}` → 204.

- Ersetzt beide Pakete im `storage_record` und zugleich die Vertrauensperson. `null` entfernt sie, auch mit laufender oder genehmigter Anfrage. Das Feld ist Pflicht. `wait_days` ist 7 bis 60, die Person muss ein anderes, vorhandenes Konto sein.
- `previous_master_key_by_recovery` muss dem Stand auf dem Server entsprechen, sonst 409. Dann war ein anderes Gerät schneller: Konto neu laden und von vorn beginnen. Dieselbe Anfrage noch einmal ergibt 204. Hat inzwischen jemand eine andere Vertrauensperson eingetragen, ergibt sie 409.
- Offene Vorgänge aus `/v1/recovery/start` enden, `finish` antwortet dann mit 401. Sitzungen und Passwort bleiben. Der Eigentümer bekommt eine E-Mail.
- Der Hauptschlüssel und die Identität bleiben dieselben. Wer den alten Recovery Key kennt und schon vorher einen `storage_record` geholt hat, kann das Konto weiterhin öffnen, auch über `/v1/recovery/finish`. Die alte Vertrauensperson hat ihn nach einem erfolgreichen `claim`, und `/v1/recovery/start` gibt ihn jedem, der die E-Mail-Adresse kennt. Der Wechsel schützt also nur, wenn vorher niemand beides hatte.
- `DELETE /v1/trusted-contact` ergibt 409, solange eine Vertrauensperson eingetragen ist, denn sie hat ein Paket mit dem Recovery Key. Ohne Vertrauensperson bleibt es bei 204.
- `DELETE /v1/trusted-for/{id}`: Die Vertrauensperson verzichtet → 204, sonst 404.
- `master_key_by_recovery` bei `PUT /v1/trusted-contact` sagt, zu welchem Recovery Key das Paket gehört. Es ist Pflicht. Passt es nicht mehr, kommt 409, damit kein zweites Gerät ein Paket mit dem alten Key hinterlegt. Ist schon jemand anderes eingetragen, kommt ebenfalls 409: Ein Wechsel geht nur zusammen mit einem neuen Recovery Key. Für dieselbe Person ist `PUT` erlaubt, etwa für eine andere Wartezeit. Eine laufende Anfrage endet dabei.

### SSO

1. Die App erzeugt einen zufälligen `verifier` (Text) und öffnet `GET /v1/sso/start?challenge=<base64url(SHA-256(verifier))>` im Browser.
2. Der Server leitet am Ende auf die eingestellte App-Adresse um, mit `?code=…` oder `?error=sso_failed`.
3. `POST /v1/sso/finish` `{code, verifier, device_name}` antwortet wie eine Anmeldung, auch mit `second_factor`. Gibt es noch kein Konto: `{registration: {sso_ticket, email}}`. Dann `POST /v1/accounts` mit `sso_ticket` statt `code`.

### Hochladen und Dateien

- Jeder Teil außer dem letzten hat genau `part_size` Byte. Höchstens 500 offene Uploads pro Konto und 8 gleichzeitige Teile, bei Gästen 8 pro Adresse und 32 pro Link. Ein Teil darf langsam ankommen, solange nie 60 Sekunden lang nichts kommt und der Schnitt über 4 KiB pro Sekunde liegt. Sonst kommt 408, und der Teil darf wiederholt werden. Unbenutzte Uploads verfallen nach 7 Tagen, bei Gästen nach 2 Stunden ohne neuen Teil und beim Löschen des Links.
- Läuft `complete` für denselben Upload schon, kommt 429 mit `Retry-After`. Danach wiederholen.
- `X-Content-SHA256` ist Pflicht.
- `PATCH /v1/files/{id}` → `{revision}`. `PUT …/blobs/{kind}` → Datei, ohne neue `revision`. Das Original lässt sich nicht ersetzen.
- `trash` und `delete` → `{ids}`. `restore` → `{ids, conflicts: [{id, existing_file_id}]}`. In `conflicts` stehen Dateien, deren Inhalt inzwischen noch einmal gesichert wurde.

### Links, Gäste und Fernseher

- Falscher `access_key`: 403 `forbidden`. Unbekannte, widerrufene und abgelaufene Links: 404. Eine Änderung am Link beendet offene Sitzungen, Besucher rufen `open` dann erneut auf.
- `DELETE /v1/public/uploads/{id}` verwirft einen angefangenen oder fertigen Upload, der noch nicht abgeschickt ist → 204. Abgeschickte, fremde und unbekannte Uploads ergeben 404. Die `upload_id` ist zufällig, und nur das Gerät, das den Upload begonnen hat, bekommt sie. Sie ist damit der Nachweis und bleibt auf dem Gerät. So kann derselbe Besucher auch nach einem neuen `open` weitermachen, andere Besucher des Links aber nicht.
- `GET /v1/public/album?after={next}` liefert die nächste Seite.
- `upload_limit` zählt Fotos und Videos, ohne Angabe 200. `accept` nimmt zusätzlich `blobs: [{kind, upload_id}]` für Versionen, die der Gast nicht mitgeschickt hat.
- Abgelaufene Links verschwinden 30 Tage nach dem Ablauf aus der Liste.
- `code` für den Fernseher hat 8 Zeichen aus `23456789ABCDEFGHJKLMNPQRSTUVWXYZ`. Er gilt 15 Minuten, danach die Verbindung bis zu 12 Stunden. `DELETE /v1/tv/{code}` geht mit dem Token des Kontos oder des Fernsehers.

### Neu nach der Abschlussprüfung

Alles davon verträgt sich mit älteren Apps. Neue Felder dürfen fehlen.

- `GET /v1/inbox` liefert höchstens 500 Einträge, die ältesten zuerst, und dann `next`. `GET /v1/inbox?after={next}` holt die nächste Seite. Ohne `next` war es die letzte. `DELETE /v1/inbox/{id}` geht für jeden Eintrag, auch für einen ohne Blobs oder einen, den die App nicht lesen kann.
- `GET /v1/public/album` endet früher als nach 500 Einträgen, wenn die Seite sonst größer als etwa 4 MiB würde. Maßgeblich ist nur `next`.
- `DELETE /v1/albums/{id}/members/{account_id}?records=true` löscht zusätzlich alle Datensätze dieser Person im Album. Das geht auch noch, wenn sie schon nicht mehr dabei ist. Ohne die Angabe bleiben ihre Kommentare wie bisher.
- Wer nicht Eigentümer ist, darf in einem Album höchstens 4 MiB an Datensätzen haben und 20.000 Stück, gelöschte mitgezählt. Danach kommt 413 `quota_exceeded`. Der Platz zählt wie bisher beim Eigentümer.
- Ein Dateischlüssel (`sealed_key` einer Datei, `sealed_file_key`) hat höchstens 512 Byte, sonst 400. Alle Alben eines Kontos haben zusammen höchstens 500.000 Einträge, sonst 409.
- Ist ein Album voll (100.000 Einträge) oder sind es alle zusammen, scheitert `PUT /v1/files/{id}` daran nicht, ebenso wenig `accept`. Die Datei wird ohne diesen Eintrag gesichert, und die Antwort nennt das Album in `full_albums: [album_id]`. Das Feld fehlt, wenn alles Platz hatte, und bei einer Wiederholung derselben Anfrage. Zusätzlich kommt der Eintrag im Abgleich als `deleted: true`, damit auch Apps ohne dieses Feld ihren Stand berichtigen. `POST /v1/albums/{id}/entries` ergibt weiterhin 409, wenn nicht alle neuen Einträge Platz haben, und ändert dann nichts. In `error.reason` steht dabei `album_full`, `current` fehlt.
- Fehlt nach einer Wiederherstellung das Original einer Datei, fehlt im Abgleich auch ihre `content_id`, und `blobs` enthält kein `original`. Dasselbe Foto lässt sich dann unter einer neuen ID noch einmal sichern.
- `GET /v1/account`: `trusted_contact.claimed_at?` sagt, seit wann die Vertrauensperson den Recovery Key hat. Beim ersten `claim` bekommt der Eigentümer eine E-Mail. `POST /v1/trusted-contact/reject` ergibt danach 409 mit `error.reason: "already_claimed"`, denn Ablehnen hilft nicht mehr. Nur ein neuer Recovery Key beendet das.
- `GET /v1/account`: `sso: {linked, allowed}`, oder `null` auf einem Server ohne SSO. `PUT /v1/account/sso` frisch: `{allowed}` → 204. `false` trennt die Verknüpfung, und eine spätere Anmeldung mit SSO stellt sie nicht wieder her, sondern ergibt 401. `true` erlaubt sie wieder. Beim Verknüpfen bekommt der Eigentümer eine E-Mail.
- `verify-email` schickt innerhalb der 10 Minuten denselben Code noch einmal und verlängert ihn. Die 5 Versuche werden dabei nicht mehr.
- Beim Anmelden und beim Öffnen von Links zählen nur Fehlversuche. Eine Grenze pro Link gibt es nicht mehr, nur noch pro Adresse.
- Ein neues Passwort und die Wiederherstellung beenden auch Fernseher, die dieses Konto verbunden hat.
- Endet die Sitzung, während eine Änderung an Passwort, Passkeys oder dem Konto noch läuft, ergibt sie 401 und ändert nichts.
- Gleichzeitige Downloads: 64 pro Konto, 32 pro Adresse und Link, 256 pro Link. Weitere warten bis zu 20 Sekunden, dann kommt 429 mit `Retry-After`, für ein Konto mit `scope: "item"`.
- `server resync` beendet alle Sitzungen. Die Apps bekommen 401 und melden sich neu an.

### Vertrauensperson

`request` → `{requested_at, available_at}`. Nach einer Ablehnung ist die nächste Anfrage erst nach 7 Tagen möglich (409). `claim` vor Ablauf der Wartezeit ergibt 403.

### Nach einer Wiederherstellung

Es fehlen: Links, Sitzungen, Passkeys, SSO-Verknüpfungen, die Vertrauensperson, laufende Uploads und noch nicht angenommene Dateien von Gästen.
