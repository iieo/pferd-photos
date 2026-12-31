#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow==12.3.0", "segno==1.6.6"]
# ///
"""Fills an iPhone simulator with photos to test with. Adds only, never deletes.

    scripts/seed-ios.py                               everything, on the only running simulator
    scripts/seed-ios.py --device <id>                 with several running ones
    scripts/seed-ios.py --only documents,media        only some of: places, media, documents, people
    scripts/seed-ios.py --name-people --server http://localhost:8080 --server-log server.log
                                                      afterwards name the people, so that the people map has something to show

What was added before is not added again, unless you say --again. Downloads are kept in ~/Library/Caches/pferd-photos-seed.

Where the pictures come from, all of them with checksum in seed-ios.json:
- places: Lorem Picsum (https://picsum.photos), photos from Unsplash under its licence.
- people: photos by NASA (https://images.nasa.gov), not protected by copyright in the United States, see
  https://www.nasa.gov/nasa-brand-center/images-and-media/. They show real astronauts, who have a say in how their
  pictures are used: only for testing, not for screenshots, advertising or this repository. NASA endorses nothing here.
- documents: drawn below. Everybody and everything in them is made up.
"""
import argparse
import hashlib
import http.client
import json
import math
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

import segno
from PIL import Image, ImageDraw, ImageFilter, ImageFont, PngImagePlugin

HERE = pathlib.Path(__file__).resolve().parent
CACHE = pathlib.Path.home() / "Library/Caches/pferd-photos-seed"
HOSTS = {"picsum.photos", "fastly.picsum.photos", "images-assets.nasa.gov"}
LARGEST = 20_000_000
PARTS = ["places", "media", "documents", "people"]
DATA = json.loads((HERE / "seed-ios.json").read_text())
NOW = datetime.now()


def stop(text):
    sys.exit(f"seed-ios: {text}")


# MARK: Simulator


def simctl(*arguments, **options):
    return subprocess.run(["xcrun", "simctl", *map(str, arguments)], check=True, text=True, stdout=subprocess.PIPE, **options).stdout


def running():
    """simctl knows simulators only, so a real iPhone can never be meant."""
    found = json.loads(simctl("list", "devices", "booted", "-j"))["devices"]
    return [device for runtime, devices in found.items() if ".iOS-" in runtime for device in devices]


def choose(wanted):
    devices = running()
    if wanted != "booted":
        devices = [device for device in devices if device["udid"].lower() == wanted.lower()]
        return devices[0] if devices else stop(f"No running iPhone simulator has the id {wanted}. Start it with: xcrun simctl boot {wanted}")
    if not devices:
        stop("No iPhone simulator is running. Start one in Xcode or with: xcrun simctl boot 'iPhone 17'")
    if len(devices) > 1:
        stop("Several simulators are running. Choose one with --device:\n" + "\n".join(f"  {device['udid']}  {device['name']}" for device in devices))
    return devices[0]


# MARK: Downloads


class OnlyKnownHosts(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, file, code, message, headers, url):
        check(url)
        return super().redirect_request(request, file, code, message, headers, url)


class Unreachable(Exception):
    pass


def check(url):
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or parts.hostname not in HOSTS:
        raise ValueError(f"unexpected address {url}")


opener = urllib.request.build_opener(OnlyKnownHosts)


def load(entry):
    """The file in the cache, or None when the address now has another picture. Then the rest goes on without it."""
    file = CACHE / f"{entry['sha256']}.jpg"
    if file.exists() and hashlib.sha256(file.read_bytes()).hexdigest() == entry["sha256"]:
        return file
    for attempt in range(3):
        try:
            check(entry["url"])
            request = urllib.request.Request(entry["url"], headers={"User-Agent": "photo-app-test-data/1.0"})
            data, end = bytearray(), time.monotonic() + 120
            with opener.open(request, timeout=30) as answer:
                while piece := answer.read(1 << 16):
                    data += piece
                    if len(data) > LARGEST or time.monotonic() > end:
                        raise ValueError("too large or too slow")
            if hashlib.sha256(data).hexdigest() != entry["sha256"]:
                raise ValueError("not the expected picture any more")
            part = file.with_suffix(".part")
            part.write_bytes(data)
            part.rename(file)
            return file
        except ValueError as error:
            print(f"  Left out {entry['url']}: {error}", file=sys.stderr)
            return None
        except (urllib.error.URLError, OSError, http.client.HTTPException) as error:
            problem = error
            time.sleep(2 * (attempt + 1))
    # Nothing was added yet, so trying again leads to no copies.
    raise Unreachable(f"{entry['url']} cannot be loaded: {problem}\nRun it again later, what is there already is kept.")


def load_all(entries):
    with ThreadPoolExecutor(3) as pool:
        return [(entry, file) for entry, file in zip(entries, pool.map(load, entries)) if file]


# MARK: What the camera writes

IPHONE = ("Apple", "iPhone 15 Pro", "iPhone 15 Pro back triple camera 6.765mm f/1.78", 1.78, 6.765, 24)
CAMERAS = [
    IPHONE,
    ("Apple", "iPhone 15 Pro", "iPhone 15 Pro back triple camera 2.22mm f/2.2", 2.2, 2.22, 13),
    ("SONY", "ILCE-7M4", "FE 24-70mm F2.8 GM II", 4.0, 35.0, 35),
    ("FUJIFILM", "X-T5", "XF23mmF2 R WR", 5.6, 23.0, 35),
    ("Canon", "Canon EOS R6", "RF50mm F1.8 STM", 2.8, 50.0, 50),
]


def moment(when, index, zone="Europe/Berlin"):
    """`when` is a date, or how long ago: "12 days", "3 years" (this very day, for looking back)."""
    count, _, unit = when.partition(" ")
    if unit == "days":
        day = NOW - timedelta(days=int(count))
    elif unit == "years":
        year = NOW.year - int(count)
        day = NOW.replace(year=year, day=28 if (NOW.month, NOW.day) == (2, 29) else NOW.day)
    else:
        day = datetime.fromisoformat(when)
    # In the daytime, and never two at the same moment.
    return day.replace(hour=9 + index * 7 % 10, minute=index * 13 % 60, second=index % 60, microsecond=0, tzinfo=ZoneInfo(zone))


def camera_data(date, camera=None, place=None, index=0, start=None, panorama=False):
    data = start or Image.Exif()
    details = data.get_ifd(0x8769)
    text = date.strftime("%Y:%m:%d %H:%M:%S")
    zone = date.strftime("%z")
    data[0x0132] = details[0x9003] = details[0x9004] = text
    details[0x9010] = details[0x9011] = details[0x9012] = f"{zone[:3]}:{zone[3:]}"
    if camera:
        data[0x010F], data[0x0110] = camera[:2]
        details[0xA433], details[0xA434] = camera[0], camera[2]
        details[0x829D], details[0x920A], details[0xA405] = camera[3:]
        details[0x829A] = 1 / [60, 125, 250, 500, 1000, 2000][index % 6]
        details[0x8827] = [50, 64, 100, 200, 400, 800][index % 6]
    if panorama:
        details[0xA401] = 6
    if place:
        # A few hundred meters apart, so that the map does not put everything on one spot.
        latitude, longitude, height = place[0] + math.sin(index) / 250, place[1] + math.cos(index) / 250, place[2]

        def degrees(value):
            value = abs(value)
            return (int(value), int(value * 60 % 60), round(value * 3600 % 60, 2))

        data.get_ifd(0x8825).update({
            0: b"\2\3\0\0", 1: "S" if latitude < 0 else "N", 2: degrees(latitude), 3: "W" if longitude < 0 else "E", 4: degrees(longitude), 5: b"\0", 6: float(height),
        })
    return data


def with_camera_data(jpeg, data):
    """Replaces only the EXIF part, the picture itself stays as it was, byte for byte."""
    parts, position = [], 2
    while jpeg[position] == 0xFF and jpeg[position + 1] != 0xDA:
        end = position + 2 + int.from_bytes(jpeg[position + 2:position + 4], "big")
        if not (jpeg[position + 1] == 0xE1 and jpeg[position + 4:position + 10] == b"Exif\0\0"):
            parts.append(jpeg[position:end])
        position = end
    exif = data.tobytes()
    return b"\xff\xd8\xff\xe1" + (len(exif) + 2).to_bytes(2, "big") + exif + b"".join(parts) + jpeg[position:]


# MARK: Places


def places(folder):
    for index, (entry, file) in enumerate(load_all(DATA["pictures"])):
        place = DATA["places"][entry["place"]]
        date = moment(entry["when"], index, place[3])
        camera = CAMERAS[index % len(CAMERAS)]
        (folder / f"IMG_{1000 + index}.JPG").write_bytes(with_camera_data(file.read_bytes(), camera_data(date, camera, place, index)))


# MARK: People


def people(folder):
    for index, (entry, file) in enumerate(load_all(DATA["people"])):
        with Image.open(file) as picture:
            data = camera_data(moment(entry["when"], index), start=picture.getexif())
        (folder / f"NASA_{100 + index}.JPG").write_bytes(with_camera_data(file.read_bytes(), data))


# MARK: Kinds of media


def media(folder, device):
    sources = {name: load(entry) for name, entry in DATA["media"].items()}
    place = DATA["places"]["madeira"]
    if file := sources["wide"]:
        data = camera_data(moment("13 days", 30, place[3]), IPHONE, place, 30, panorama=True)
        (folder / "IMG_2000.JPG").write_bytes(with_camera_data(file.read_bytes(), data))
    if file := sources["large"]:
        alps = DATA["places"]["zermatt"]
        data = camera_data(moment("2023-08-12", 31, alps[3]), CAMERAS[2], alps, 31)
        (folder / "DSC02001.JPG").write_bytes(with_camera_data(file.read_bytes(), data))
        with Image.open(file) as picture:
            blurred = picture.resize((1600, 1067)).filter(ImageFilter.GaussianBlur(14))
        blurred.save(folder / "IMG_2002.JPG", quality=88, exif=camera_data(moment("2023-08-12", 32, alps[3]), IPHONE, alps, 32))
    if file := sources["moving"]:
        # The same bytes twice.
        copy = with_camera_data(file.read_bytes(), camera_data(moment("12 days", 33, place[3]), IPHONE, place, 33))
        for name in ("IMG_2003.JPG", "IMG_2003 2.JPG"):
            (folder / name).write_bytes(copy)
        dates = [moment(when, 34 + index, place[3]).strftime("%Y-%m-%dT%H:%M:%S%z") for index, when in enumerate(["13 days", "13 days", "9 days", "12 days", "12 days", "11 days", "11 days"])]
        print("  Making videos, a Live Photo and a burst, about a minute …")
        made = subprocess.run(["xcrun", "swift", "-suppress-warnings", HERE / "seed-ios-media.swift", file, folder, str(place[0]), str(place[1]), *dates], capture_output=True, text=True)
        if made.returncode:
            print("  Left out videos, Live Photo and burst, Swift says:\n" + made.stderr[-1500:], file=sys.stderr)
            for half in ("live.jpg", "live.mov"):
                (folder / half).unlink(missing_ok=True)
    frames = []
    for step in range(16):
        frame = Image.new("RGB", (480, 480), "#f3efe6")
        x, y = 240 + 130 * math.cos(step * math.tau / 16), 240 + 130 * math.sin(step * math.tau / 16)
        ImageDraw.Draw(frame).ellipse((x - 50, y - 50, x + 50, y + 50), fill="#c8553d")
        frames.append(frame)
    frames[0].save(folder / "animation.gif", save_all=True, append_images=frames[1:], duration=60, loop=0)
    screenshot(folder / "IMG_2010.PNG", device, moment("60 days", 41))


def screenshot(target, device, date):
    """Photos recognises a screenshot by this comment, `simctl` does not write it."""
    raw = target.with_name("raw.png")
    simctl("io", device["udid"], "screenshot", raw, stderr=subprocess.DEVNULL)
    note = PngImagePlugin.PngInfo()
    note.add_itxt("XML:com.adobe.xmp", (
        '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" '
        'xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"><exif:UserComment>Screenshot</exif:UserComment>'
        f"<photoshop:DateCreated>{date:%Y-%m-%dT%H:%M:%S}</photoshop:DateCreated></rdf:Description></rdf:RDF></x:xmpmeta>"))
    with Image.open(raw) as picture:
        picture.convert("RGB").save(target, pnginfo=note)
    raw.unlink()


# MARK: Documents

FONTS = pathlib.Path("/System/Library/Fonts/Supplemental")
SANS, BOLD, TYPED, HAND = "Arial.ttf", "Arial Bold.ttf", "Courier New.ttf", "Bradley Hand Bold.ttf"


class Paper:
    """A sheet that is written from top to bottom."""

    def __init__(self, width, height, font=SANS, size=30, color="#fdfcf8", ink="#222", edge=60):
        self.picture = Image.new("RGB", (width, height), color)
        self.draw = ImageDraw.Draw(self.picture)
        self.font, self.size, self.ink, self.edge, self.y = font, size, ink, edge, edge

    def text(self, text="", size=None, font=None, align="left", ink=None, x=None):
        """A bar puts what follows it at the right edge."""
        size = size or self.size
        font = ImageFont.truetype(FONTS / (font or self.font), size)
        left, right = self.edge if x is None else x, self.picture.width - self.edge
        for line in text.split("\n"):
            first, _, last = line.partition("|")
            if align == "center":
                self.draw.text((self.picture.width / 2, self.y), first, ink or self.ink, font, anchor="ma")
            else:
                self.draw.text((left, self.y), first, ink or self.ink, font)
            if last:
                self.draw.text((right, self.y), last, ink or self.ink, font, anchor="ra")
            self.y += round(size * 1.4)
        return self

    def line(self, color="#999"):
        self.draw.line((self.edge, self.y + 6, self.picture.width - self.edge, self.y + 6), color, 2)
        self.y += 22
        return self

    def code(self, content, side, x, y):
        code = segno.make(content, error="m")
        plain = Image.new("1", code.symbol_size(border=0), 1)
        for row, cells in enumerate(code.matrix):
            for column, cell in enumerate(cells):
                plain.putpixel((column, row), 0 if cell else 1)
        self.picture.paste(plain.resize((side, side), Image.NEAREST).convert("RGB"), (x, y))
        return self

    def silhouette(self, x, y, width, height):
        self.draw.rectangle((x, y, x + width, y + height), "#cfd6da")
        middle = x + width / 2
        self.draw.ellipse((middle - width * .2, y + height * .18, middle + width * .2, y + height * .55), "#7f8c94")
        self.draw.pieslice((middle - width * .38, y + height * .6, middle + width * .38, y + height * 1.4), 180, 360, "#7f8c94")
        return self


def on_table(paper, table, turn):
    """Like photographed: lies a little askew on a table, with a shadow and grain."""
    sheet = paper.picture.convert("RGBA").rotate(turn, Image.BICUBIC, expand=True)
    size = (round(sheet.width * 1.2), round(sheet.height * 1.15))
    grain = Image.effect_noise((size[0] // 2, size[1] // 2), 14).resize(size).convert("RGB")
    ground = Image.blend(Image.new("RGB", size, table), grain, 0.12)
    spot = ((size[0] - sheet.width) // 2, (size[1] - sheet.height) // 2)
    shadow = Image.new("L", size, 0)
    shadow.paste(sheet.getchannel("A").point(lambda value: value // 2), (spot[0] + 10, spot[1] + 14))
    ground.paste((20, 18, 15), (0, 0), shadow.filter(ImageFilter.GaussianBlur(14)))
    ground.paste(sheet, spot, sheet)
    return ground


def drawn():
    """Name, picture and when it was taken."""
    yield "receipt-de", on_table(Paper(620, 1150, TYPED, 28, edge=40)
        .text("MUSTERMARKT", 44, BOLD, "center").text("Musterstraße 1\n80000 Musterstadt\nTel. 000 000000", align="center").text()
        .text("|EUR").text("Vollkornbrot|3,49\nMilch 1,5 %  2 x 1,19|2,38\nÄpfel 1,2 kg|3,59\nBergkäse|5,99\nTomaten|2,79\nPfand|0,25").line()
        .text("SUMME|18,49", 38, BOLD).text("EC-Karte|18,49").text().text("MwSt. 7 %|1,19\nMwSt. 19 %|0,04").text()
        .text("Datum 12.11.2026   17:42\nBon-Nr. 0042  Kasse 3").text().text("Vielen Dank für Ihren Einkauf!\nMUSTER, kein echter Beleg", align="center"), "#6b4f3a", 2.5), "2026-11-12"
    yield "receipt-en", on_table(Paper(560, 900, TYPED, 28, edge=40)
        .text("SAMPLE CAFE", 42, BOLD, "center").text("12 Example Street\nReceipt #1077", align="center").text()
        .text("2 Flat white|£7.20\n1 Carrot cake|£4.10\n1 Orange juice|£3.40").line().text("Subtotal|£14.70\nService 10%|£1.47").text("TOTAL|£16.17", 36, BOLD)
        .text("Paid by card").text().text("Thank you!\nSPECIMEN, not a real receipt", align="center"), "#3d4a45", -3), "2026-04-18"
    yield "invoice-de", on_table(Paper(1000, 1400, size=28)
        .text("Beispiel Elektro GmbH", 40, BOLD).text("Beispielweg 5, 00000 Musterstadt", 22).text().text("Frau\nMia Beispiel\nMusterstraße 1\n00000 Musterstadt").text()
        .text("Rechnung", 48, BOLD).text("Rechnungsnummer: 2026-0815\nRechnungsdatum: 03.09.2026\nKundennummer: 4711").line()
        .text("Position|Betrag", font=BOLD).text("Waschmaschine Muster 3000|449,00 €\nLieferung und Anschluss|39,00 €").line().text("Nettobetrag|410,08 €\nMwSt. 19 %|77,92 €").text("Gesamtbetrag|488,00 €", 34, BOLD).text()
        .text("Bitte überweisen Sie den Betrag bis zum 17.09.2026.\nIBAN: DE00 0000 0000 0000 0000 00\nGarantie: 24 Monate ab Kaufdatum.").text().text("MUSTER, keine echte Rechnung", 22), "#c9b79c", 1), "2026-09-05"
    yield "invoice-en", Paper(1000, 1300, size=30)\
        .text("Sample Studio Ltd", 42, BOLD).text("INVOICE", 60, BOLD).text("Invoice number: INV-0001\nDate of issue: 2 March 2026\nDue date: 1 April 2026").text().text("Bill to:\nAlex Example").line()\
        .text("Description|Amount", font=BOLD).text("Website design|$1,200.00\nHosting, 12 months|$96.00").line().text("Amount due|$1,296.00", 38, BOLD).text().text("SPECIMEN, not a real invoice", 24).picture, "2026-03-02"
    yield "letter-de", on_table(Paper(1000, 1400, size=29)
        .text("Hausverwaltung Muster\nPostfach 0000, 00000 Musterstadt", 24).text().text("Mia Beispiel\nMusterstraße 1\n00000 Musterstadt").text("|Musterstadt, 8. Oktober 2026").text()
        .text("Ablesung der Heizkosten", 34, BOLD).text().text("Sehr geehrte Frau Beispiel,\n\nam Dienstag, den 20. Oktober 2026, lesen wir zwischen\n8 und 12 Uhr die Zähler in Ihrer Wohnung ab. Bitte sorgen\nSie dafür, dass die Heizkörper frei zugänglich sind.\n\nWenn Sie nicht zu Hause sind, rufen Sie uns bitte\nvorher an.\n\nMit freundlichen Grüßen").text("T. Muster", 48, HAND).text("Hausverwaltung Muster").text().text("MUSTER, kein echter Brief", 22), "#8a7f70", -1.5), "2026-10-10"
    yield "contract-de", Paper(1000, 1400, size=28)\
        .text("Mietvertrag", 52, BOLD, "center").text("MUSTER", 30, align="center").text().text("zwischen Tom Muster (Vermieter)\nund Mia Beispiel (Mieterin)").text().text("§ 1 Mietsache", font=BOLD).text("Vermietet wird die Wohnung Musterstraße 1, 2. Stock,\n3 Zimmer, 74 m².").text()\
        .text("§ 2 Mietzeit", font=BOLD).text("Das Mietverhältnis beginnt am 1. Mai 2024.").text().text("§ 3 Miete", font=BOLD).text("Die Miete beträgt monatlich 900,00 €, dazu kommen\nNebenkosten von 180,00 €.").text().text("§ 4 Kaution", font=BOLD).text("Die Kaution beträgt 2.700,00 €.").text().text()\
        .text("T. Muster|M. Beispiel", 46, HAND).line().text("Vermieter|Mieterin", 24).picture, "2024-04-20"
    card = Paper(1000, 630, size=27, color="#e4eee6", edge=50)
    card.text("PERSONALAUSWEIS  ·  IDENTITY CARD", 34, BOLD).text("MUSTER, kein echter Ausweis  ·  SPECIMEN", 24, ink="#b3261e").silhouette(50, 170, 270, 350)
    card.y = 165
    for label, value in [("Name / Surname", "BEISPIEL"), ("Vorname / Given name", "MIA"), ("Geburtsdatum / Date of birth", "01.01.1990"), ("Ausweisnummer / Card no.", "X00000000"), ("Gültig bis / Date of expiry", "31.12.2030")]:
        card.text(label, 20, ink="#5b6b60", x=360).text(value, 32, BOLD, x=360)
    card.draw.text((950, 440), "MUSTER", "#b9cdbf", ImageFont.truetype(FONTS / BOLD, 70), anchor="ra")
    yield "id-card", on_table(card, "#4a4038", 2), "2025-02-11"
    library = Paper(1000, 630, size=30, color="#dfe7f5", edge=50)
    library.text("Sample City Library", 46, BOLD).text("Membership card  ·  SPECIMEN").silhouette(680, 170, 250, 320)
    library.y = 220
    library.text("Name: Alex Example\nMember no.: 000 123 456\nValid until: 12/2027").code("SPECIMEN 000123456", 150, 50, 430)
    yield "member-card", on_table(library, "#7a6a58", -2), "2025-06-03"
    boarding = Paper(1300, 560, size=28, edge=50)
    boarding.text("BOARDING PASS|SPECIMEN AIR", 42, BOLD).line().text("Passenger: EXAMPLE / ALEX MX").text("MUC → FNC", 80, BOLD).text(f"Flight XX 0123     Date {moment('14 days', 0):%d %b}     Seat 14A", 34, BOLD).text("Gate G22     Boarding 09:35     Departure 10:05").text("Not a real ticket", 22).code("SPECIMEN BOARDING PASS", 220, 1030, 240)
    yield "boarding-pass", on_table(boarding, "#2f3e4e", 1.5), "15 days"
    ticket = Paper(1200, 520, size=28, color="#f6dfd3", edge=50)
    ticket.text("EINTRITTSKARTE", 32, BOLD).text("Sommerkonzert im Park", 58, BOLD).text("Orchester Musterstadt").text().text("Samstag, 11. Juli 2026, Einlass 18:30 Uhr\nReihe 7, Platz 12     Preis 24,00 €").text("MUSTER, nicht gültig", 22).code("MUSTER EINTRITTSKARTE", 190, 950, 270)
    yield "concert-ticket", on_table(ticket, "#5d5a53", -2), "2026-07-10"
    yield "business-card", on_table(Paper(900, 520, size=28, edge=60)
        .text().text("Alex Example", 54, BOLD).text("Garden designer", 32, ink="#4b7a55").text().text("Sample Gardens Ltd\n12 Example Street\nPhone +00 000 000000\nalex@example.org\nwww.example.org"), "#a58f78", 3), "2025-10-21"
    yield "qr-code", Paper(900, 1050, size=40)\
        .text("Scan me", 70, BOLD, "center").code("https://example.org", 600, 150, 220).picture, "2026-02-14"
    yield "wifi", on_table(Paper(800, 1000, size=36)
        .text("WLAN für Gäste", 60, BOLD, "center").text().text("Netzwerk: Gast-Muster\nPasswort: muster-1234-gast").code("WIFI:T:WPA;S:Gast-Muster;P:muster-1234-gast;;", 420, 190, 380), "#8c9a8e", -1), "2026-08-02"
    yield "note", on_table(Paper(800, 1000, HAND, 52, "#fff6b8", "#1f3a6e")
        .text("Einkaufszettel", 72).text("Milch\nBrot\nÄpfel\nKaffee\nBatterien AA").text().text("Oma anrufen!\nSchlüssel an Tom geben"), "#b89f80", 4), "3 days"
    plan = Paper(1300, 850, size=27, edge=50)
    plan.text("Medikationsplan", 46, BOLD).text("für: Mia Beispiel, geb. 01.01.1990|Stand: 02.12.2026").text("MUSTER, erfundene Angaben, keine Empfehlung", 22, ink="#b3261e").line()
    for row in [("Wirkstoff", "Stärke", "morgens", "mittags", "abends", "Hinweis"), ("Musterol", "5 mg", "1", "0", "0", "nach dem Essen"), ("Beispielin", "20 mg", "1", "0", "1", "mit Wasser"), ("Vitamin Muster", "1000 IE", "0", "1", "0", "nur im Winter")]:
        for x, cell in zip((50, 330, 510, 670, 830, 990), row):
            plan.draw.text((x, plan.y), cell, plan.ink, ImageFont.truetype(FONTS / (BOLD if row[0] == "Wirkstoff" else SANS), 27))
        plan.y += 50
        plan.line("#ccc")
    plan.text().text("Praxis Dr. Muster, Musterstadt, Tel. 000 000000")
    yield "medication", plan.picture, "2026-12-03"
    yield "recipe", on_table(Paper(900, 1200, size=32, color="#fbf3e4")
        .text("Grandma's Pancakes", 56, BOLD).text("Serves 4  ·  20 minutes", 26).line().text("Ingredients", 38, BOLD).text("250 g flour\n500 ml milk\n3 eggs\n1 pinch of salt\nButter for the pan").text()
        .text("Method", 38, BOLD).text("1. Whisk milk and eggs.\n2. Stir in flour and salt.\n3. Let it rest for ten minutes.\n4. Fry until golden on both sides."), "#94785a", -2), "2025-11-30"


def documents(folder):
    home = DATA["places"]["munich"]
    for index, (name, picture, when) in enumerate(drawn()):
        picture.save(folder / f"{name}.jpg", quality=90, exif=camera_data(moment(when, 50 + index), IPHONE, home, 50 + index))


# MARK: Names


def name_people(device, server, log):
    """Goes through the app like a person: account, backup, faces, then one name after the other."""
    ios = HERE.parent / "ios"
    if server and not re.fullmatch(r"http://localhost(:\d+)?", server):
        stop("--server has to be on this computer, for example http://localhost:8080. The test makes an account there.")
    if server and not (log and log.is_file()):
        stop("--server also needs --server-log, the test reads the code for the new account there.")
    for path, script in [(ios / "FaceModel/FaceModel.mlpackage", "ios/scripts/face-model.sh"), (ios / "Generated", "scripts/build-ios.sh")]:
        if not path.exists():
            stop(f"{path.relative_to(HERE.parent)} is missing. Run {script} first.")
    names = ";".join(f"{person['name']}={person['when']}" for person in DATA["people"] if "name" in person)
    variables = {"TEST_RUNNER_SEED_PEOPLE": names} | ({"TEST_RUNNER_BACKUP_SERVER": server, "TEST_RUNNER_BACKUP_LOG": str(log.resolve())} if server else {})
    print("Building the app and naming the people, about ten minutes …")
    done = subprocess.run(
        ["xcodebuild", "test", "-quiet", "-project", ios / "PhotosApp.xcodeproj", "-scheme", "PhotosApp", "-destination", f"id={device['udid']}",
         "-parallel-testing-enabled", "NO", "-only-testing:PhotosAppUITests/BackupWalkthroughTests/testSeedPeople",
         *(["-derivedDataPath", os.environ["DERIVED_DATA"]] if "DERIVED_DATA" in os.environ else [])],
        env=os.environ | variables)
    if done.returncode:
        stop("Naming did not work, the reason is above. Running it again goes on where it stopped.")
    print("Done. In the app: Search, “Wer mit wem” (“Who with whom”).")


# MARK: Start


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--device", default="booted", metavar="ID", help="id of a running simulator")
    parser.add_argument("--only", default=",".join(PARTS), metavar="PARTS", help="comma between them: " + ", ".join(PARTS))
    parser.add_argument("--again", action="store_true", help="add it even if it is already there")
    parser.add_argument("--name-people", action="store_true", help="name the people in the app through a UI test")
    parser.add_argument("--server", help="local server for a new account, not needed when the app already has one")
    parser.add_argument("--server-log", type=pathlib.Path, help="file with the output of this server")
    options = parser.parse_args()
    sys.stdout.reconfigure(line_buffering=True)
    parts = [part.strip() for part in options.only.split(",") if part.strip()]
    if unknown := set(parts) - set(PARTS):
        stop(f"Unknown: {', '.join(sorted(unknown))}. Possible: {', '.join(PARTS)}.")
    device = choose(options.device)
    print(f"Simulator {device['name']} ({device['udid']})")

    # In the simulator itself, so erasing it also forgets this.
    CACHE.mkdir(parents=True, exist_ok=True)
    note = pathlib.Path(device["dataPath"]) / "Library/pferd-photos-seed.json"
    there = set(json.loads(note.read_text())) if note.exists() else set()
    for part in PARTS:
        if part not in parts:
            continue
        if part in there and not options.again:
            print(f"{part}: already there")
            continue
        print(f"{part}: preparing")
        with tempfile.TemporaryDirectory() as folder:
            folder = pathlib.Path(folder)
            try:
                {"places": places, "media": lambda target: media(target, device), "documents": documents, "people": people}[part](folder)
            except Unreachable as problem:
                stop(problem)
            files = sorted(folder.iterdir())
            if not files:
                stop(f"Nothing left to add for {part}.")
            # Sorted, so both halves of the Live Photo and the whole burst stay together.
            for start in range(0, len(files), 30):
                simctl("addmedia", device["udid"], *files[start:start + 30])
            print(f"{part}: {len(files)} files added")
        there.add(part)
        note.write_text(json.dumps(sorted(there)))
    if options.name_people:
        name_people(device, options.server, options.server_log)


if __name__ == "__main__":
    main()
