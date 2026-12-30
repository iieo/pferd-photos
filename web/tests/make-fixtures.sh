#!/usr/bin/env bash
# Generates photos and videos for the tests, nothing of it shows anybody or any place.
set -euo pipefail
cd "$(dirname "$0")"
out=.fixtures
[[ -f $out/done ]] && exit 0
rm -rf "$out" && mkdir -p "$out"
# Without the comments of ffmpeg: the client hides them, and then no download equals its fixture.
make() {
    local target="${*: -1}"
    ffmpeg -nostdin -loglevel error -y "${@:1:$#-1}" -fflags +bitexact -flags:v +bitexact \
        -flags:a +bitexact "$target"
}

for i in $(seq 1 24); do
    size=1600x1200
    ((i % 5 == 0)) && size=1200x1600
    make -f lavfi -i "gradients=s=$size:c0=hsl($((i * 47 % 360))\,0.6\,0.45):c1=hsl($(((i * 47 + 60) % 360))\,0.7\,0.75):x0=0:y0=0:x1=1200:y1=1200:seed=$i:nb_colors=2" \
        -frames:v 1 -q:v 4 "$out/$i.jpg" 2>/dev/null ||
        make -f lavfi -i "gradients=s=$size:seed=$i:nb_colors=3" -frames:v 1 -q:v 4 "$out/$i.jpg"
    make -i "$out/$i.jpg" -vf "scale=400:400:force_original_aspect_ratio=increase" -q:v 6 "$out/$i.thumb.jpg"
done
# 40 seconds and about 60 MB, more than a browser loads ahead.
make -f lavfi -i "testsrc2=s=1280x720:r=30:d=40,noise=alls=50:allf=t" -f lavfi -i "sine=440:d=40" \
    -c:v libx264 -preset veryfast -b:v 12M -maxrate 12M -bufsize 6M -pix_fmt yuv420p -g 30 \
    -c:a aac -movflags +faststart "$out/video.mp4"
make -i "$out/video.mp4" -c copy "$out/video.mov"
# As much per second as the small version has. Cameras write the index last.
make -i "$out/video.mp4" -c:v libx264 -preset veryfast -b:v 5M -maxrate 5M -bufsize 5M -g 60 \
    -c:a copy "$out/late.mp4"
make -i "$out/late.mp4" -c copy -movflags +faststart "$out/stream.mp4"
make -i "$out/late.mp4" -c copy "$out/stream.mov"
make -f lavfi -i "testsrc2=s=320x180:r=15:d=3" -c:v libx264 -pix_fmt yuv420p "$out/small.mp4"
# Guests may not send this format.
make -i "$out/small.mp4" -c:v libvpx -b:v 200k -deadline realtime "$out/small.webm"
# It claims to be VVC, which no browser plays.
make -f lavfi -i "testsrc2=s=320x180:r=15:d=3" -c:v mpeg4 -b:v 300k "$out/odd.mp4"
LC_ALL=C sed -i.bak 's/mp4v/vvc1/g' "$out/odd.mp4" && rm "$out/odd.mp4.bak"
make -i "$out/video.mp4" -frames:v 1 -vf scale=400:-1 "$out/video.thumb.jpg"

cp "$out/1.jpg" "$out/gps.jpg"
exiftool -q -overwrite_original -GPSLatitude=48.137 -GPSLatitudeRef=N -GPSLongitude=11.575 \
    -GPSLongitudeRef=E -DateTimeOriginal="2026:06:14 11:42:00" -OffsetTimeOriginal="+02:00" \
    -Make=Testcam -Model="Testcam 5" -XMP-exif:GPSLatitude=48.137 -XMP-exif:GPSLongitude=11.575 \
    "$out/gps.jpg"
make -i "$out/small.mp4" -c copy -metadata location="+48.1370+011.5750/" \
    -metadata creation_time=2026-06-14T09:42:00Z "$out/gps.mp4"
make -i "$out/gps.mp4" -c copy -metadata location="+48.1370+011.5750/" \
    -metadata creation_time=2026-06-14T09:42:00Z "$out/gps.mov"
# As an iPhone films. Its encoder leaves data of its own in the stream, which must not count as unknown.
hevc=(-c:v libx265 -x265-params log-level=error)
[[ $(uname) == Darwin ]] && hevc=(-c:v hevc_videotoolbox -b:v 1M)
make -f lavfi -i "testsrc2=s=640x360:r=30:d=3" "${hevc[@]}" -pix_fmt yuv420p -tag:v hvc1 \
    -metadata location="+48.1370+011.5750/" -metadata creation_time=2026-06-14T09:42:00Z "$out/iphone.mov"
make -i "$out/2.jpg" -vf scale=200:-1 -frames:v 1 "$out/picture.gif"
location=(-XMP-exif:GPSLatitude=48.137 -XMP-exif:GPSLongitude=11.575)
exiftool -q -overwrite_original "${location[@]}" "$out/picture.gif"
make -i "$out/2.jpg" -vf scale=200:-1 -frames:v 1 "$out/gps.png"
exiftool -q -overwrite_original -z "${location[@]}" -PNG:Comment="Geheimort 48.137" "$out/gps.png"
# HEIC needs macOS or libheif.
if command -v sips >/dev/null; then
    sips -s format heic "$out/gps.jpg" --out "$out/gps.heic" >/dev/null
elif command -v heif-enc >/dev/null; then
    heif-enc -q 60 "$out/gps.jpg" -o "$out/gps.heic" >/dev/null
fi
magick "$out/gps.jpg" -resize 300x -interlace JPEG "$out/progressive.jpg"
# Larger than one part of an upload (8 MiB).
make -f lavfi -i "nullsrc=s=4000x3000,geq=random(1)*255:128:128" -frames:v 1 -q:v 1 "$out/large.jpg"
touch "$out/done"
