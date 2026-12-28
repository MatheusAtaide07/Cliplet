#!/bin/sh
# Runs the UI test on a throwaway simulator, against the local stand-in for Supabase.
# The simulators you use, and what is in them, are left alone.
#
#   development/UITests/run.sh ["iPhone 17"]
#
# Needs Xcode, XcodeGen, and what ../supabase/tests/run.sh needs. Leaves one picture per step in
# screenshots/. CLIPLET_BUILD_DIR: where to build, to reuse it between runs.
set -eu
cd "$(dirname "$0")"
here=$(pwd)

if [ "${1:-}" != --with-server ]; then
  exec ../supabase/tests/run.sh "$here/run.sh" --with-server "${1:-iPhone 17}"
fi

work=$(mktemp -d /tmp/cliplet-ui.XXXXXX)
build=${CLIPLET_BUILD_DIR:-$work/build}
sim=
cleanup() {
  [ -n "$sim" ] && { xcrun simctl shutdown "$sim"; xcrun simctl delete "$sim"; } >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

sim=$(xcrun simctl create cliplet-ui-test "$2")
xcrun simctl boot "$sim" # starts up while the app builds

xcodegen -q
rm -rf screenshots
mkdir screenshots
log="$here/screenshots/xcodebuild.log"
status=0
run() {
  TEST_RUNNER_CLIPLET_TEST_URL=$CLIPLET_TEST_URL TEST_RUNNER_CLIPLET_TEST_KEY=$CLIPLET_TEST_KEY \
    TEST_RUNNER_CLIPLET_SCREENSHOTS="$here/screenshots" \
    xcodebuild -project ClipletUITests.xcodeproj -scheme Cliplet -destination "id=$sim" \
    -derivedDataPath "$build" "$@" >>"$log" 2>&1 || status=$?
}
# These add entries, and FlowTests starts from none.
run -skip-testing:UITests/BottomBarTests -skip-testing:UITests/GridTests test
# The themes again, and the others, on a dark device.
xcrun simctl ui "$sim" appearance dark
export TEST_RUNNER_CLIPLET_DEVICE_DARK=1
run -only-testing:UITests/ThemeTests -only-testing:UITests/BottomBarTests \
  -only-testing:UITests/GridTests test-without-building
grep -E 'error:|Test Case.*(passed|failed|skipped)|\*\* ' "$log" | sort -u || true
[ $status -eq 0 ] || echo "The full log is in $log" >&2
exit $status
