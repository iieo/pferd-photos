#!/bin/sh
# Runs the tests in a running emulator: test.sh [de-DE|en-US] [class or class#method]
# With SHOTS=<folder> the screenshots end up there. The emulator needs pictures first, see seed.sh. The tests move and restore pictures, never use a real phone.
set -eu
cd "$(dirname "$0")/.."
adb="${ANDROID_HOME:?}/platform-tools/adb"
case "$("$adb" get-serialno)" in emulator-*) ;; *) echo "Only for emulators." >&2; exit 1 ;; esac
app=$(sed -n 's/^APP_ID=//p' brand.properties)
language=${1:-de-DE}
only=${2:-}
failed=0

run() {
    output=$("$adb" shell am instrument -w -e class "$1" "$app.test/androidx.test.runner.AndroidJUnitRunner")
    echo "$output"
    echo "$output" | grep -q '^OK (' || failed=1
    # Clearing the app also removes its screenshots.
    if [ -n "${SHOTS:-}" ]; then "$adb" pull -q "/sdcard/Android/data/$app/cache/shots/." "$SHOTS/" > /dev/null 2>&1 || true; fi
}

fresh() {
    "$adb" shell pm clear "$app" > /dev/null
    "$adb" shell cmd locale set-app-locales "$app" --locales "$language"
}

./gradlew -q :app:assembleDebug :app:assembleDebugAndroidTest
"$adb" install -r -t app/build/outputs/apk/debug/app-debug.apk > /dev/null
"$adb" install -r -t app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk > /dev/null

if [ -z "$only" ]; then
    for name in askingTwiceThenSettings onlyChosenPhotos; do
        fresh
        run "photos.app.AccessTest#$name"
    done
fi
fresh
for permission in READ_MEDIA_IMAGES READ_MEDIA_VIDEO READ_MEDIA_VISUAL_USER_SELECTED ACCESS_MEDIA_LOCATION; do
    "$adb" shell pm grant "$app" "android.permission.$permission"
done
if [ -n "$only" ]; then run "$only"; else run photos.app.ShareTest,photos.app.WalkthroughTest; fi
exit $failed
