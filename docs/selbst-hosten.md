# Selbst hosten

Der Server speichert nur verschlüsselte Daten und hat keinen Schlüssel, mit dem er Fotos öffnen könnte. Sichtbar sind für dich als Betreiber: E-Mail-Adressen, Gerätenamen, Zeitpunkte, Größe und Zahl der Dateien und wer mit wem ein Album teilt.

Zwei Dinge schützt das nicht, und deine Nutzer sollten sie kennen:

- **Links und Fernseher.** Ihre Webseite kommt von deinem Server. Das Geheimnis eines Links schickt der Browser nie mit, aber die Seite selbst liest es, um die Fotos zu öffnen. Wer den Server betreibt oder übernimmt, kann eine veränderte Seite ausliefern, die das Geheimnis verrät. Damit sind alle Fotos des geteilten Albums lesbar. Die Apps betrifft das nicht, sie bringen ihren Code selbst mit.
- **Schwache Passwörter.** In der Datenbank liegt zu jedem Konto ein Paket, das sich mit dem Passwort öffnen lässt. Wer eine Kopie der Datenbank hat, kann Passwörter in Ruhe durchprobieren, ohne dass der Server ihn bremst. Jeder Versuch kostet 128 MiB Arbeitsspeicher und Rechenzeit. Ein langes, zufälliges Passwort hält das aus, ein erratbares nicht. Behandle Sicherungen der Datenbank deshalb wie Passwörter. Der Recovery Key ist zufällig und lässt sich so nicht finden.

Du brauchst einen Rechner mit Docker, einen Domainnamen und einen Reverse Proxy mit TLS.

## Starten

1. `cp .env.example .env`
2. In `.env` mindestens `PHOTOS_PUBLIC_URL` und `DATABASE_PASSWORD` eintragen. Die Adresse steckt in Links, Passkeys und in der Signatur beim Recovery Key. Ändere sie später nicht mehr.
3. `docker compose up -d --build`
4. `curl -i http://127.0.0.1:8080/healthz` antwortet mit 200.

Der Server läuft ohne Root-Rechte als Nutzer 65532 und hört nur auf `127.0.0.1`. Nach außen führt der Reverse Proxy.

## Reverse Proxy

Ohne TLS sind die Apps nicht sicher, denn die Anmeldung wäre unterwegs lesbar. Mit Caddy reicht:

```
photos.example.org {
    reverse_proxy 127.0.0.1:8080
}
```

Caddy begrenzt von sich aus weder Dauer noch Größe. Lass es dabei: Der Server passt selbst auf, und ein fester Wert für `read_body` bräche langsame Uploads ab.

Bei nginx:

```
location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_http_version 1.1;
    proxy_request_buffering off;
    client_max_body_size 40m;
    client_body_timeout 90s;
    proxy_send_timeout 90s;
    proxy_read_timeout 600s;
    send_timeout 600s;
}
```

Diese Zeiten zählen bei nginx zwischen zwei Datenstücken, nicht für die ganze Übertragung. `proxy_read_timeout` ist so lang, weil der Server beim Zusammensetzen großer Videos eine Weile nichts sendet.

Schalte am Proxy keine Komprimierung für `/v1` ein, auch nicht `gzip` oder `encode` für alles. An der Größe komprimierter Antworten ließe sich etwas über geheime Inhalte ablesen. Die Seiten unter `/s` und `/tv` schickt der Server schon komprimiert.

Eine Anfrage hat höchstens 32 MiB, ein Teil eines Uploads 8 MiB. Der Server bricht einen Teil ab, wenn 60 Sekunden lang nichts ankommt oder er im Schnitt langsamer als 4 KiB pro Sekunde ist. Beim Herunterladen darf ein Gerät 10 Minuten stillstehen und holt danach den Rest. Auch dort gilt der Schnitt von 4 KiB pro Sekunde.

Beim Anmelden und bei Links zählen nur Fehlversuche. Netze, aus denen sich jemand schon einmal angemeldet hat, merkt sich der Server als Prüfsumme. Dort sperren ihn Fehlversuche von anderswo nicht aus.

Gleichzeitige Downloads sind begrenzt: 64 pro Konto, 32 pro Adresse und Link, 256 pro Link. Weitere warten bis zu 20 Sekunden. In `compose.yaml` stehen dazu eine Grenze für offene Dateien und eine für den Arbeitsspeicher. Mit `SERVER_MEMORY` in `.env` änderst du sie.

Die Grenzen gegen Ausprobieren zählen pro Adresse des Besuchers. Der Server liest sie aus `X-Forwarded-For`, aber nur, wenn die Anfrage aus einem Netz in `PHOTOS_TRUSTED_PROXIES` kommt. Compose stellt dort `172.16.0.0/12` ein. Benutzt dein Docker andere Netze, trag sie ein (`docker network inspect photos_default`). Mach den Port nicht ohne Proxy öffentlich, solange dieses Netz eingetragen ist: Besucher könnten sonst ihre Adresse fälschen.

## Leute einladen

Registrieren kann sich nur, wer eine Einladung hat:

```
docker compose exec server /server invite anna@example.org
```

Der Befehl gibt den Einladungscode aus und schickt ihn auch per E-Mail, wenn ein Mailserver eingerichtet ist. Er gilt 14 Tage und nur für diese Adresse. Mit `PHOTOS_REGISTRATION=open` kann sich jeder anmelden, mit `closed` niemand.

### E-Mail

Mit `PHOTOS_SMTP_URL` und `PHOTOS_SMTP_FROM` verschickt der Server Codes und Warnungen, zum Beispiel wenn eine Vertrauensperson Zugriff anfragt.

Es geht auch ohne. Dann holst du den sechsstelligen Code selbst und gibst ihn weiter:

```
docker compose exec server /server register-code anna@example.org
```

Er gilt 10 Minuten und 5 Versuche. Fragt in dieser Zeit noch jemand nach einem Code für dieselbe Adresse, bleibt es derselbe. Die Warnungen fehlen in diesem Fall. Nutze die Vertrauensperson deshalb nur mit Mailserver.

## Sichern

Alles Wichtige liegt im Speicher: Fotos, Alben, Mitglieder, Kommentare und die verschlüsselten Kontoschlüssel. Sichere also zuerst den Ordner oder Bucket, am einfachsten mit der Zweitkopie.

Nur in der Datenbank stehen: E-Mail-Adressen, Anmeldungen, Passkeys, SSO-Verknüpfungen, Links, eigene Speichergrenzen, die Vertrauensperson und Fotos von Gästen, die noch niemand angenommen hat. Eine Sicherung davon:

```
docker compose exec -T database pg_dump -U photos -Fc --exclude-table-data=repairs photos > photos.dump
```

Speichere sie verschlüsselt, siehe oben. Lass `--exclude-table-data=repairs` nicht weg. In dieser Tabelle stehen Merker für gerade laufende Änderungen. Ein alter Merker könnte nach dem Einspielen neuere Dateien löschen.

### Zweitkopie

`PHOTOS_MIRROR` nimmt einen zweiten Bucket oder Ordner, am besten bei einem anderen Anbieter. Ein Ordner muss zusätzlich in `compose.yaml` eingebunden sein und dem Nutzer 65532 gehören, siehe unten bei „S3 statt Ordner“. Der Server gleicht stündlich ab. `docker compose exec server /server mirror` macht es sofort.

- Neues und Geändertes kommt beim nächsten Abgleich an.
- Gelöschtes bleibt in der Kopie noch `PHOTOS_MIRROR_DELETE_DAYS` Tage, normalerweise 30. Zusammen mit dem Papierkorb können Fotos also bis zu 60 Tage nach dem Löschen noch dort liegen. Sag das deinen Nutzern.
- Gelöscht wird in der Kopie nur, was jemand in dieser Datenbank gelöscht hat. Fehlt eine Datei im Speicher, ohne dass sie jemand gelöscht hat, bleibt sie in der Kopie. Das gilt auch für alles, was eine frühere Datenbank dort hinterlassen hat, etwa nach `recover` oder wenn du mit derselben `.env` einen neuen Server anfängst. Der Server meldet solche Dateien stündlich im Log und lässt sie liegen, bis du entschieden hast. Was jemand danach löscht, verschwindet auch dort nach der eingestellten Zeit. Wie du entscheidest, steht unter „Übrig gebliebene Dateien“.
- Schaltest du `PHOTOS_MIRROR` ab und später wieder ein, weiß der Server nicht, was in der Zwischenzeit gelöscht wurde. Auch diese Dateien bleiben in der Kopie, bis du entscheidest.
- Fehlt im Speicher ein Foto, das die Datenbank noch kennt, oder ist es dort beschädigt, behält die Zweitkopie ihre Fassung. Das Log nennt den Pfad unter `the second copy keeps it`, und `server mirror` meldet einen Fehler. Kopier die Datei dann von der Zweitkopie an denselben Pfad im Speicher zurück.
- Ersetzt jemand seinen Recovery Key, überschreibt der Server die Kontodatei sofort auch in der Zweitkopie. Ist sie gerade nicht erreichbar, passiert es beim nächsten Abgleich. Solange lässt sich das Konto aus der Kopie noch mit dem alten Recovery Key öffnen. Alte Versionen in einem Bucket mit Versionierung, Snapshots und ältere Sicherungen der Datenbank enthalten den alten Stand weiterhin. Der Server kann sie nicht löschen, begrenze deshalb ihre Aufbewahrung.
- Die Zugangsdaten beider Speicher liegen auf demselben Server. Wer ihn übernimmt, kann auch die Kopie löschen. Dagegen hilft nur Versionierung oder Objektsperre beim zweiten Anbieter.

### Übrig gebliebene Dateien

Der Server löscht nur, was ein Nutzer gelöscht hat, was zu einem gescheiterten Schreibvorgang gehört oder was nie fertig hochgeladen wurde. Kennt die Datenbank eine Datei nicht, kann auch die Datenbank unvollständig sein. Solche Dateien bleiben liegen, und das Log meldet sie einmal am Tag.

```
docker compose exec server /server orphans
```

listet sie auf, getrennt nach Speicher und Zweitkopie, jeweils mit einem Code. Gelistet wird im Speicher nur, was älter als zwei Tage ist. Schau genau hin, bevor du etwas entfernst: Ein ganzes Konto oder viele Fotos deuten auf eine verlorene oder veraltete Datenbank hin. Dann hilft eine neuere Sicherung oder `recover`, und die Dateien sind vielleicht das Letzte, was von den Fotos übrig ist. Einzelne Dateien können Reste eines Absturzes sein.

```
docker compose exec server /server orphans --delete <code>
```

entfernt genau die gezeigte Liste. Hat sich seitdem etwas geändert, passt der Code nicht mehr. Im Speicher ist sie sofort weg. In der Zweitkopie beginnt erst die normale Wartezeit, und ab dann gilt die Kopie als Kopie dieser Datenbank.

## Wiederherstellen

### Die Datenbank ist weg, der Speicher noch da

Ist die Datenbank leer, der Speicher aber nicht, startet der Server absichtlich nicht. So geht es weiter:

1. `docker compose stop server`
2. `docker compose run --rm server recover`
3. `docker compose up -d`

`recover` zeigt am Ende, wie viel zurück ist und wie viel ausgelassen wurde. Beschädigte Dateien nennt das Log. Sie bleiben im Speicher liegen, auch wenn ein ganzes Konto wegen einer fehlenden `account.json` ausgelassen wurde. Hast du eine Zweitkopie, kopiere das Fehlende von dort zurück und fange mit einer leeren Datenbank noch einmal an.

Fehlt zu einem Foto das Original, kommt der Rest trotzdem zurück. Das Foto gilt dann als nicht gesichert, und ein Gerät, das es noch hat, kann es noch einmal sichern.

Die Zweitkopie gehörte zur alten Datenbank. Was dort übrig ist und in der neuen Datenbank fehlt, bleibt deshalb liegen, bis du `server orphans` geprüft und bestätigt hast. Neue Löschungen gelten auch dort nach der eingestellten Zeit.

Fotos aus dem Papierkorb sind wieder dort, und ihre 30 Tage beginnen neu.

Danach sind alle Konten gesperrt. Jeder übernimmt sein Konto in der App mit dem Recovery Key und bestätigt seine E-Mail-Adresse. Die App synchronisiert dann neu. Was nur in der Datenbank stand, fehlt.

Ohne Mailserver gibst du den Code aus. Die Kontonummer zeigt die App, du brauchst sie von der Person selbst:

```
docker compose exec server /server claim-code <kontonummer> anna@example.org
```

Die Leerzeichen, mit denen die App die Kontonummer gliedert, kannst du mit abtippen. Der Code gilt nur für dieses Konto, 10 Minuten und 5 Versuche. Vergewissere dich, mit wem du sprichst: Wer die Adresse bekommt, erhält künftig die Alben, die andere an sie freigeben. In das Konto kommt trotzdem niemand ohne Recovery Key.

### Der Speicher ist weg

Stell `PHOTOS_STORAGE` auf die Zweitkopie um oder kopiere sie samt `mirror.json` an den alten Ort. Nutzt du die Zweitkopie direkt, entferne `PHOTOS_MIRROR` oder nenne dort einen neuen Ort. Zeigen beide auf denselben Ort, startet der Server nicht. Leg dann eine leere Datenbank an und führe `recover` aus wie oben.

Was die Zweitkopie nur noch wegen der Verzögerung aufhebt, bleibt dabei weg und wird nach der eingestellten Zeit gelöscht. Hat jemand versehentlich oder böswillig viel gelöscht, holst du es mit `recover --with-deleted` zurück. Dann kommt aber auch alles wieder, was die Leute absichtlich gelöscht haben. Fotos, die erst nach dem letzten Abgleich gelöscht wurden, können in jedem Fall wieder auftauchen.

### Aus einer Sicherung der Datenbank

Eine alte Sicherung kennt weder Fotos noch Konten, die danach dazukamen. Nimm sie nur, wenn sie frisch ist, sonst lieber `recover`. Halte den Server vorher an. Nach dem Einspielen und vor dem Start:

```
docker compose run --rm server resync
```

Der Speicher weiß, welche Fotos jemand nach der Sicherung aus dem Papierkorb geholt hat. Sie liegen danach wieder in der Mediathek. Die übrigen Fotos im Papierkorb bekommen neue 30 Tage. Wer nach der Sicherung seinen Recovery Key ersetzt hat, behält den neuen, und die Vertrauensperson aus der Sicherung fällt dann weg. Außerdem fangen alle Apps beim Abgleich von vorn an, und alte Merker verschwinden. Ohne diesen Schritt übersehen die Apps Änderungen.

`resync` beendet alle Sitzungen, auch die von Fernsehern und Besuchern, und laufende Anfragen von Vertrauenspersonen. Alle melden sich neu an. Das ist nötig, denn die Sicherung kennt auch Geräte, die jemand danach abgemeldet hat, etwa ein gestohlenes Telefon.

Das kann `resync` nicht wissen, darum musst du dich kümmern:

- **Passwörter.** Wer sein Passwort nach der Sicherung geändert hat, hat jetzt wieder das alte. Sag allen, sie sollen es noch einmal ändern.
- **Links.** Links, die jemand nach der Sicherung gelöscht oder mit einem Passwort versehen hat, gehen wieder wie vorher. Ihre Besitzer müssen sie prüfen und noch einmal löschen.
- **Gelöschte Fotos.** Was jemand nach der Sicherung endgültig gelöscht hat, kennt die Datenbank jetzt wieder. Es taucht in den Apps auf, auch wenn der Inhalt im Speicher schon fehlt. Die Zweitkopie löscht es nicht mehr, und wenn du von dort Fehlendes zurückkopierst, ist es ganz wieder da. Der Server kann ein gelöschtes Foto dann nicht von einem verlorenen unterscheiden und behält es lieber. Sag allen, sie sollen es noch einmal löschen.
- **Passkeys und SSO.** Auch hier gilt der Stand der Sicherung.
- **Neuere Konten und Fotos.** Sie liegen noch im Speicher, aber die Datenbank kennt sie nicht. `server orphans` zeigt sie nach zwei Tagen. Lösche sie nicht. Mit `recover` in eine leere Datenbank kommen sie zurück.

Kennt die Datenbank Konten, der Speicher ist aber leer, startet der Server nicht. Meist ist dann eine Platte nicht eingehängt.

## S3 statt Ordner

`PHOTOS_STORAGE=s3://bucket` oder `s3://bucket/ordner`, dazu Adresse und Schlüssel wie in `.env.example`. Der Bucket muss privat sein. Der Schlüssel braucht nur Rechte zum Lesen, Schreiben, Löschen und Auflisten in diesem Bucket. Richte dort eine Regel ein, die abgebrochene Multipart-Uploads nach einigen Tagen löscht.

Bei einem Ordner (`PHOTOS_FOLDER` oder für die Zweitkopie) muss der Nutzer 65532 schreiben dürfen: `sudo chown 65532:65532 /srv/photos`.

## Anmelden über OpenID Connect

Trag beim Anbieter die Adresse `https://photos.example.org/v1/sso/callback` ein und setze die `PHOTOS_OIDC_`-Variablen. Der Anbieter muss `email` und `email_verified` liefern.

Hat eine bestätigte Adresse schon ein Konto, wird sie beim ersten Mal damit verknüpft. Du vertraust dem Anbieter also, Adressen richtig zu prüfen. Der Besitzer bekommt eine E-Mail und kann die Verknüpfung in der App trennen, wenn die App das anbietet. Zum Entschlüsseln brauchen die Leute weiterhin ihr Passwort oder ihren Recovery Key.

## Eigene Apps und Passkeys

Passkeys gehen nur mit Domainnamen, nicht mit einer IP-Adresse. `PHOTOS_APPLE_APP_IDS` und `PHOTOS_ANDROID_APPS` sagen den Geräten, welche Apps Links und Passkeys dieser Domain benutzen dürfen. Trag nur Apps ein, denen du vertraust.

## Seiten für Links und Fernseher

Sie sind im Image enthalten, aus demselben Quellstand wie der Server, und liegen unter `/s/` und `/tv`. Startest du den Server ohne Docker, zeigt `PHOTOS_WEB_DIR` auf den Ordner mit dem Build. Ohne ihn antworten diese Adressen mit 404, alles andere läuft normal.

## Was automatisch aufgeräumt wird

| Was | Wann |
|---|---|
| Papierkorb | nach 30 Tagen |
| nicht verwendete Uploads | nach 7 Tagen, bei Gästen nach 2 Stunden ohne neuen Teil |
| Anmeldungen ohne Nutzung | nach 180 Tagen |
| abgelaufene Links | 30 Tage nach dem Ablauf |
| unfertige Uploads ohne Eintrag in der Datenbank | täglich, wenn sie älter als 2 Tage sind |
| bekannte Netze eines Kontos | 180 Tage nach der letzten Nutzung |

Andere Dateien, die die Datenbank nicht kennt, räumt der Server nicht von selbst auf, siehe „Übrig gebliebene Dateien“.

## Lizenzen

Die Lizenztexte liegen im Image: `/LICENSE` für Pferd Photos selbst und `/licenses.txt` für alles, was im Server steckt. `docker compose cp server:/licenses.txt .` holt die Datei heraus. Die Webseite hat ihre eigene Liste, sie ist dort verlinkt.

## Aktualisieren

Neue Version holen, vorher die Datenbank sichern, dann `docker compose up -d --build`. Änderungen an der Datenbank macht der Server beim Start selbst. Ein Zurück auf die alte Version ist danach nur mit der Sicherung möglich.

## Wenn etwas nicht geht

`docker compose logs server` zeigt, was passiert. Im Log stehen keine Passwörter, Codes oder E-Mail-Adressen. Bei beschädigten Dateien steht dort der Pfad mit den IDs. `PHOTOS_DEV_LOG_CODES` und `PHOTOS_DEV_RATE_LIMIT_FACTOR` sind nur für die Entwicklung: Das erste schreibt Codes ins Log, das zweite lockert die Grenzen gegen Ausprobieren.
