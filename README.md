# Pferd Photos

A private photo library for family and friends that you host yourself. Photos and videos are encrypted on the phone before they are uploaded. The server only stores encrypted data and has no key to open your pictures.

> **Status: in development.** The iPhone app and the server work and are being tested in the simulator. The app has not been tested on a real iPhone yet, and no outside expert has reviewed the encryption. Don't use it as the only place for photos you can't replace.

<p>
  <img src="docs/screenshots/photos.jpg" width="24%" alt="Photo timeline grouped by day in the light theme">
  <img src="docs/screenshots/photos-dark.jpg" width="24%" alt="Photo timeline in the dark theme">
  <img src="docs/screenshots/edit.jpg" width="24%" alt="Editing the exposure of a photo">
  <img src="docs/screenshots/menu.jpg" width="24%" alt="Menu with the state of the backup">
</p>
<p>
  <img src="docs/screenshots/share.jpg" width="24%" alt="Sharing an album with people and links">
  <img src="docs/screenshots/search.jpg" width="24%" alt="Search with memories and categories">
  <img src="docs/screenshots/map.jpg" width="24%" alt="Map of all photos">
  <img src="docs/screenshots/backup.jpg" width="24%" alt="Backup settings">
</p>

## What it does

- **Timeline:** all photos in an even grid. Pinch to zoom, swipe up on a photo for details.
- **Backup:** photos, videos, Live Photos and bursts, also in the background. The original is always kept.
- **Free up space:** removes photos from the iPhone only after the server has confirmed every part of them.
- **Sharing:** albums with people, links with an expiry date and password, uploads from guests, comments, likes and a TV view. The location of a photo is not included.
- **Search:** by subject, text, place and date, in German and English. It runs on the device.
- **People:** finds faces on the device, once you turn it on. Name people, see all their photos and who appears with whom.
- **Editing:** light, crop, redaction and drawing for photos, trimming for videos. The original is kept.
- **Locked albums:** open only with Face ID or the device passcode and are never shared automatically.
- **Clean up:** large videos, blurred pictures, old screenshots and exact duplicates.
- **Import:** from Google Takeout, Ente Photos exports or a folder.

## Security

- Every file has its own key. Files are encrypted with XChaCha20-Poly1305, and the password is protected with Argon2id.
- Each account has a recovery key of 24 words. Without the password, the recovery key or a trusted person you chose beforehand, nobody can open the photos, not even the person running the server.
- If the database is lost, the server can rebuild it from the storage folder. An optional second copy can live somewhere else.
- The server does see email addresses, device names, times, file sizes and who shares albums with whom.
- Shared links open in a web page that comes from the server. Whoever controls the server could change that page and read the albums shared this way.

The exact format is described in [docs/krypto-format.md](docs/krypto-format.md). The limits are explained in [docs/selbst-hosten.md](docs/selbst-hosten.md).

## Run the server

You need Docker, a domain and a reverse proxy with TLS.

```sh
cp .env.example .env   # set PHOTOS_PUBLIC_URL and DATABASE_PASSWORD
docker compose up -d --build
curl -i http://127.0.0.1:8080/healthz
```

The full guide, including the reverse proxy, S3 storage, the second copy and recovery, is in [docs/selbst-hosten.md](docs/selbst-hosten.md).

## Build the iPhone app

You need a Mac with Apple silicon, Xcode and Rust. The app runs on iOS 18 or later.

```sh
./scripts/build-ios.sh          # builds the shared Rust library
open ios/PhotosApp.xcodeproj
```

Then choose an iPhone simulator and press Run. For a real iPhone, select your own team under "Signing & Capabilities". Name, icon, colours and server address for your own version are in `ios/Config/Brand.xcconfig`, see [ios/README.md](ios/README.md).

## Project structure

| Folder | Content |
| --- | --- |
| `core/` | Encryption, file format and location removal (Rust) |
| `client/`, `ffi/`, `wasm/` | Shared client for sync, upload and sharing, with bindings for the apps and the web |
| `server/` | Server (Rust, Postgres, storage in a folder or S3) |
| `ios/` | iPhone app and widget (SwiftUI) |
| `android/` | Android app, on hold until the iPhone app is finished |
| `web/` | Pages for shared links and TV |
| `docs/` | Plan, API, data model, encryption format and hosting guide (in German) |

## Licence

[AGPL-3.0](LICENSE), the same licence as [easy-ente](https://github.com/mschmidm/easy-ente).

The people map and the way people are named are modelled on easy-ente by mschmidm, with permission. Pferd Photos is not affiliated with Ente. The photos in the screenshots are example pictures.
