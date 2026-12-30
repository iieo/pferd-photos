# Server

Speichert verschlüsselte Fotos, prüft Rechte und kann selbst nichts davon lesen. Die Schnittstelle steht in `docs/schnittstelle.md`, die Anleitung für den Betrieb in `docs/selbst-hosten.md`.

## Entwicklungsserver

Ein Befehl startet Postgres in Docker und den Server auf `127.0.0.1:8080` mit Ordnerspeicher:

```
./server/dev.sh
```

- Registrieren kann sich jeder, ohne Einladung. Der Code aus der E-Mail steht im Log.
- Daten liegen in `server/.dev/`. `./server/dev.sh --fresh` löscht sie samt der Datenbank `photos` und beginnt von vorn. Andere Datenbanken im selben Container bleiben.
- In der App `http://localhost:8080` als Server eintragen, nicht `127.0.0.1`. Der Name fließt in die Signatur beim Recovery Key ein und muss zu `PHOTOS_PUBLIC_URL` passen. Im Android-Emulator hilft `adb reverse tcp:8080 tcp:8080`.
- Ein zweiter Server daneben: `PHOTOS_LISTEN=127.0.0.1:8090 PHOTOS_PUBLIC_URL=http://localhost:8090 ./server/dev.sh`. Beide teilen sich Datenbank und Ordner.
- Liegt `web/dist/index.html` beim Start da, liefert der Server die Seiten unter `/s/` und `/tv` aus. `/s/<pfad>` ist die Datei `web/dist/<pfad>`, alles andere unter `/s/` ist `index.html`. `/tv` ist `tv.html`, falls es sie gibt, sonst ebenfalls `index.html`. Der Build braucht also `base: "/s/"`.

## Tests

```
docker run -d --name photos-test-db -p 127.0.0.1:55432:5432 \
    -e POSTGRES_USER=photos -e POSTGRES_PASSWORD=photos -e POSTGRES_DB=photos \
    postgres:16 -c fsync=off -c max_connections=300
cargo test -p photo-server
```

Jeder Test legt eine eigene Datenbank an und löscht sie wieder. Eine andere Postgres-Adresse nennst du beim Bauen: `PHOTOS_TEST_POSTGRES=postgres://photos:photos@127.0.0.1:55442 cargo test -p photo-server`. Antwortet der Server mit 500, druckt der Test die letzten Fehler aus dem Log.

Der Test mit S3 läuft nur auf Wunsch:

```
docker run -d --name photos-test-s3 -p 127.0.0.1:55434:7070 \
    -e ROOT_ACCESS_KEY=photostest -e ROOT_SECRET_KEY=photostest \
    --entrypoint sh versity/versitygw:latest \
    -c 'mkdir -p /tmp/s3/photos && exec versitygw --port :7070 posix /tmp/s3'
cargo test -p photo-server --test storage -- --ignored
```

Ob der Server bei 50.000 Fotos so schnell ist wie bei 200, misst ein eigener Test, der etwa 2 Minuten dauert:

```
cargo test -p photo-server --test library -- --ignored --nocapture
```

## Aufbau

| Datei | Inhalt |
|---|---|
| `routes/mod.rs` | alle Routen, getrennt nach offen, Gast und Konto |
| `auth.rs` | wer fragt |
| `sync.rs` | wer was sieht, Sperren und Änderungen für `/v1/changes` |
| `store.rs` | Ablage in Ordner oder S3 |
| `repair.rs` | hält Speicher und Datenbank gleich, auch nach Abbruch und Absturz |
| `recover.rs`, `mirror.rs`, `jobs.rs` | Wiederherstellung, Zweitkopie, Aufräumen |
| `orphans.rs` | Dateien, die niemand gelöscht hat und die Datenbank nicht kennt |
