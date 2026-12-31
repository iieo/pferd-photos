<div align="center">
  <img src="docs/screenshots/icon.webp" width="96" alt="">
  <h1>Pferd Photos</h1>
  <p><strong>Your family's photos on your own server, encrypted end to end.</strong></p>
  <p>A native iPhone app and a server you host yourself. Photos are encrypted on the phone, and the server has no key to open them.</p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/licence-AGPL--3.0-16181d" alt="Licence: AGPL-3.0"></a>
    <img src="https://img.shields.io/badge/iOS-18%2B-16181d" alt="iOS 18 or later">
    <img src="https://img.shields.io/badge/server-Rust%20%2B%20Postgres-16181d" alt="Server: Rust and Postgres">
    <img src="https://img.shields.io/badge/status-in%20development-b3261e" alt="Status: in development">
  </p>
</div>

<p align="center">
  <img src="docs/screenshots/photos.webp" width="24%" alt="Timeline with photos grouped by day">
  <img src="docs/screenshots/memories.webp" width="24%" alt="Look back at this day one year ago, over the whole screen">
  <img src="docs/screenshots/edit.webp" width="24%" alt="Editor with a slider for the exposure">
  <img src="docs/screenshots/share.webp" width="24%" alt="Sharing an album with people and links">
</p>

> [!WARNING]
> Pferd Photos is still in development. So far it has only been tested in the simulator, not on a real iPhone, and no outside expert has reviewed the encryption. Don't use it as the only place for photos you can't replace.

[Features](#features) · [Security](#security) · [Host it yourself](#host-it-yourself) · [Build the app](#build-the-app) · [Documentation](#documentation) · [Licence](#licence)

## Features

| Feature | What it does |
| --- | --- |
| **Timeline** | All photos in an even grid. Pinch to zoom, swipe up on a photo for its details. |
| **Backup** | Photos, videos, Live Photos and bursts, also in the background. The original is always kept. |
| **Memories** | Photos and videos of this day in earlier years over the whole screen. Tap to move on, hold to stop. |
| **Search** | By subject, text, place and date, in German and English. It runs on the device. |
| **People** | Finds faces on the device once you turn it on. Name people and see who appears with whom. Needs a model that is [loaded separately](ios/README.md). |
| **Sharing** | Albums with people, links with an expiry date and password, guest uploads, comments, likes and a TV view. The location is never included. |
| **Editing** | Light, crop, redaction and drawing for photos, trimming for videos. |
| **Locked albums** | Open only with Face ID, Touch ID or the device passcode and are never shared automatically. |
| **Space** | Removes photos from the iPhone only after the server has confirmed every part of them. Finds large videos, blurred pictures and exact duplicates. |
| **Import** | From Google Takeout, Ente Photos exports or a folder. |

<p align="center">
  <img src="docs/screenshots/search.webp" width="24%" alt="Search with memories and categories">
  <img src="docs/screenshots/map.webp" width="24%" alt="Map with the number of photos per area">
  <img src="docs/screenshots/photos-dark.webp" width="24%" alt="Timeline in dark mode">
  <img src="docs/screenshots/menu.webp" width="24%" alt="Menu with the state of the backup">
</p>

## Security

- **Encryption:** every file has its own key and is encrypted with XChaCha20-Poly1305. The password is protected with Argon2id.
- **Recovery:** each account has a recovery key of 24 words. Without the password, that key or a trusted person chosen beforehand, nobody can open the photos, not even the person running the server.
- **Lost database:** the server can rebuild it from the storage folder. An optional second copy can live somewhere else.

**What the server can see:** email addresses, device names, times, file sizes and who shares albums with whom.

**What shared links rely on:** they open in a web page that comes from the server. Whoever controls the server could change that page and read the albums shared this way. The app is not affected.

The [encryption format](docs/krypto-format.md) and the [limits of the protection](docs/selbst-hosten.md) are documented in detail.

## Host it yourself

You need Docker, a domain and a reverse proxy with TLS.

```sh
git clone https://github.com/iieo/pferd-photos.git
cd pferd-photos
cp .env.example .env          # set PHOTOS_PUBLIC_URL and DATABASE_PASSWORD
docker compose up -d --build
curl -i http://127.0.0.1:8080/healthz
```

The last command answers with `200` when the server is ready. The [hosting guide](docs/selbst-hosten.md) explains the reverse proxy, S3 storage, the second copy and recovery.

## Build the app

You need a Mac with Apple silicon, Xcode and [Rust](https://rustup.rs).

```sh
./scripts/build-ios.sh        # builds the shared Rust library
open ios/PhotosApp.xcodeproj
```

Choose an iPhone simulator and press Run. For a real iPhone, first select your own team under "Signing & Capabilities".

**Test photos:** `scripts/seed-ios.py` fills a running simulator with places, documents, videos and people. It needs [uv](https://docs.astral.sh/uv/), the [app guide](ios/README.md#testdaten) says more.

**Your own brand:** name, icon, colours and server address are set in `ios/Config/Brand.xcconfig`. The [app guide](ios/README.md) describes every setting.

## How it is built

The encryption exists once, in Rust, and is shared by the app, the server and the web pages.

| Folder | Content |
| --- | --- |
| [`core/`](core) | Encryption, file format and location removal |
| [`client/`](client), [`ffi/`](ffi), [`wasm/`](wasm) | Sync, upload and sharing, with bindings for the apps and the web |
| [`server/`](server) | Server with Postgres, storage in a folder or S3 |
| [`ios/`](ios) | iPhone app and widget in SwiftUI |
| [`web/`](web) | Pages for shared links and the TV view |
| [`android/`](android) | Android app, on hold until the iPhone app is finished |

## Documentation

The documentation is written in German.

- [Hosting guide](docs/selbst-hosten.md)
- [App guide](ios/README.md), with settings and tests
- [Encryption format](docs/krypto-format.md)
- [Data model](docs/datenmodell.md)
- [Server API](docs/schnittstelle.md)
- [Plan](docs/bauplan.md)

## Licence

Pferd Photos is free software under the [AGPL-3.0](LICENSE), the same licence as [easy-ente](https://github.com/mschmidm/easy-ente).

The people map and the way people are named are modelled on easy-ente by mschmidm, with permission. Pferd Photos is not affiliated with Ente. The photos in the screenshots are example pictures from [Lorem Picsum](https://picsum.photos).
