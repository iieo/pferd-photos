#!/bin/sh
# Copies pictures and videos into a running emulator: seed.sh <folder on this computer> <folder on the device, e.g. DCIM/Camera>
set -eu
adb="${ANDROID_HOME:?}/platform-tools/adb"
case "$("$adb" get-serialno)" in emulator-*) ;; *) echo "Only for emulators." >&2; exit 1 ;; esac
"$adb" shell mkdir -p "/sdcard/$2"
"$adb" push -q "$1"/. "/sdcard/$2/" > /dev/null
"$adb" shell content call --method scan_volume --uri content://media --arg external_primary > /dev/null
