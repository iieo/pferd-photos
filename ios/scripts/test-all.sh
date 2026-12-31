#!/usr/bin/env zsh
# Builds once and spreads all tests over two simulators, in short groups. What each test needs is in ios/README.md.
#   SIM_A=<id> SIM_B=<id> BACKUP_SERVER=http://localhost:… BACKUP_LOG=… BACKUP_STORAGE=… SHARING_FOLDER=… ios/scripts/test-all.sh <folder for the results> [group]...
# Both simulators need the photos from the README, SIM_B also several of the same people. Some thousand photos only matter for "large".
# With names of groups only those run, for example after a repair. Also possible:
#   DERIVED_DATA=…  a folder that exists already, for a quick build
#   PICTURES=…      every picture as a small JPG, as soon as its group is done
#   DELETE=1        also the tests that delete the library of SIM_A
# Not in here: the update test, it needs the old app.
set -eu
cd "${0:A:h}/.."
out=${1:?"Where to put the results?"}; shift; mkdir -p "$out"; out=${out:A}
: ${SIM_A:?} ${SIM_B:?} ${BACKUP_SERVER:?} ${BACKUP_LOG:?} ${BACKUP_STORAGE:?} ${SHARING_FOLDER:?}
wanted=($@)
derived=${DERIVED_DATA:-$out/build}
export TEST_RUNNER_BACKUP_SERVER=$BACKUP_SERVER TEST_RUNNER_BACKUP_LOG=$BACKUP_LOG TEST_RUNNER_BACKUP_STORAGE=$BACKUP_STORAGE TEST_RUNNER_SHARING_FOLDER=$SHARING_FOLDER

room() {
  local free=$(df -g /System/Volumes/Data | awk 'END { print $4 }')
  (( free >= 6 )) || { echo "Only $free GB free, stopping."; exit 1; }
}

pictures() {
  [[ -n ${PICTURES:-} ]] || return 0
  local raw="$out/$1.raw"; mkdir -p "$PICTURES"
  xcrun xcresulttool export attachments --path "$out/$1.xcresult" --output-path "$raw" > /dev/null 2>&1 || return 0
  python3 -I - "$raw" "$PICTURES" "$1" <<'PY'
import json, pathlib, re, subprocess, sys
raw, target, group = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
for test in json.loads((raw / 'manifest.json').read_text()):
    for file in test['attachments']:
        source = raw / file['exportedFileName']
        if source.suffix != '.png': continue
        # "<name>_<number>_<id>.png"
        name = re.sub(r'_\d+_[0-9A-F-]{36}\.png$', '', file['suggestedHumanReadableName'])
        subprocess.run(['sips', '-s', 'format', 'jpeg', '-s', 'formatOptions', '80', '--resampleWidth', '450', source, '--out', target / f'{group}-{re.sub(r"[^A-Za-z0-9äöüÄÖÜß_-]", "-", name)}.jpg'], stdout=subprocess.DEVNULL)
PY
  rm -rf "$raw"
}

# run <group> <simulator> <test>... Goes on after a failure, the summary counts.
run() {
  local name=$1 sim=$2; shift 2
  (( ! $#wanted )) || [[ -n ${wanted[(re)$name]:-} ]] || return 0
  room
  rm -rf "$out/$name.xcresult" "$SHARING_FOLDER/failed"
  xcodebuild test-without-building -xctestrun "$tests" -destination "id=$sim" -parallel-testing-enabled NO -only-testing:${^@} -resultBundlePath "$out/$name.xcresult" > "$out/$name.log" 2>&1 || true
  print -r -- "$(date +%T) $name: $(grep -cE "^Test Case .* passed|^✔ Test .* passed" "$out/$name.log") passed, $(grep -cE "^Test Case .* failed|^✘ Test .* failed" "$out/$name.log") failed, $(grep -cE "^Test Case .* skipped|^➜ .* skipped" "$out/$name.log") skipped"
  pictures $name
}

room
if [[ -z ${SKIP_BUILD:-} ]]; then
  xcodebuild build-for-testing -project PhotosApp.xcodeproj -scheme PhotosApp -derivedDataPath "$derived" -destination "id=$SIM_A" -quiet
  # A copy, so that another build cannot change the app in the middle of the tests. Takes no space on APFS.
  rm -rf "$out/products"; mkdir -p "$out/products"
  cp -Rc "$derived"/Build/Products/Debug-iphonesimulator "$derived"/Build/Products/PhotosApp_*.xctestrun "$out/products/"
fi
tests=$(print -r -- "$out"/products/PhotosApp_*.xctestrun([1]))
for sim in $SIM_A $SIM_B; do xcrun simctl bootstatus $sim -b > /dev/null; done

setup=PhotosAppUITests/BackupWalkthroughTests look=PhotosAppUITests/WalkthroughTests
{
  run extras $SIM_A PhotosAppUITests/ExtrasWalkthroughTests
  run search $SIM_A $look/{testSearchStacksAndDuplicates,testMemories,testAlbumsSearchAndMenu}
  run setup $SIM_A $setup/{testSetupBackupAndFreeSpace,testAccessibilityAudit}
  run main $SIM_A $setup/testMainPages
  run layout $SIM_A PhotosAppUITests/LayoutTests
  run photos $SIM_A $look/{testGridZoomAndSelection,testPhotoView,testDate,testVideo}
  run edit $SIM_A PhotosAppUITests/EditWalkthroughTests
  run setup-looks $SIM_A $setup/{testDark,testLargeText,testEnglish,testLandscape}
  run sharing-looks $SIM_A $setup/testSharingLooks
} &
{
  run faces $SIM_B PhotosAppUITests/FaceWalkthroughTests
  run lock $SIM_B PhotosAppUITests/LockWalkthroughTests
  run system $SIM_B $look/{testImport,testShareAndDelete,testWidget}
  run albums $SIM_B $look/{testAlbumFromStartToEnd,testAlbumSearch,testMenuPages}
  run pages $SIM_B $look/{testPagesInEveryLook,testAccessibilityAudit}
  run looks $SIM_B $look/{testDark,testLargeText,testEnglish,testLandscape}
} &
wait

# Two people, so both simulators at the same time. Either both of a pair or none.
for pair in sharing:testSharingOwner:testSharingGuest sharing-more:testSharingMoreOwner:testSharingMoreGuest; do
  parts=(${(s.:.)pair})
  (( ! $#wanted )) || [[ -n ${wanted[(re)$parts[1]]:-} ]] || continue
  rm -f "$SHARING_FOLDER"/*(.N)
  wanted+=($parts[1]-owner $parts[1]-guest)
  run $parts[1]-owner $SIM_A $setup/$parts[2] &
  run $parts[1]-guest $SIM_B $setup/$parts[3] &
  wait
done

# Alone: these count uploads in the log of the server or measure time.
run unit $SIM_A PhotosAppTests
TEST_RUNNER_BACKUP_LARGE=1 run large $SIM_B $look/testLargeLibrary $setup/{testLargeBackup,testSignInAgain}
# The second one empties the library, so it comes last.
[[ -z ${DELETE:-} ]] || TEST_RUNNER_BACKUP_DELETE=1 run merge $SIM_A $look/testMergeDuplicates
[[ -z ${DELETE:-} ]] || TEST_RUNNER_BACKUP_DELETE=1 run delete $SIM_A $setup/testPhotosOnlyInBackup

grep -hE "^Test Case .*(passed|failed|skipped)|^✘|Test run with|error: -\[" "$out"/*.log | sort -u > "$out/summary.txt"
! grep -E "failed|^✘|error:" "$out/summary.txt"
