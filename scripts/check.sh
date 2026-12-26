#!/bin/sh
# Runs every automated check, with independent parts in parallel.
# --ui also runs the slower iOS UI tests, split across two simulators.
# Simulators are temporary, so runs in other worktrees cannot collide.
set -eu
cd "$(dirname "$0")/.."

ui=
case "${1-}" in
  '') ;;
  --ui) ui=1 ;;
  *) echo 'Usage: scripts/check.sh [--ui]' >&2; exit 2 ;;
esac

logs=.build/check-logs
rm -rf "$logs"
mkdir -p "$logs"
simulators=
jobs=
cleanup() {
  for job in $jobs; do kill "${job#*:}" 2>/dev/null || true; done
  for id in $simulators; do
    xcrun simctl shutdown "$id" >/dev/null 2>&1 || true
    xcrun simctl delete "$id" || true
  done
}
trap cleanup EXIT
trap 'exit 130' INT TERM

start() { # name, command...
  name=$1; shift
  echo "Running: $name (log: $logs/$name.log)"
  "$@" >"$logs/$name.log" 2>&1 &
  jobs="$jobs $name:$!"
}
failed=
finish() {
  for job in $jobs; do
    if wait "${job#*:}"; then echo "Passed:  ${job%%:*}"
    else failed=1; echo "FAILED:  ${job%%:*} (see $logs/${job%%:*}.log)"; fi
  done
  jobs=
}

worker() { cd worker && npm ci && npm run typecheck && npm test; }
# Keep simulator signing on: an unsigned app cannot use the Keychain.
xcode() {
  xcodebuild -project ios/BabyCryMonitor.xcodeproj -scheme BabyCryMonitor \
    -derivedDataPath .build/xcode -parallel-testing-enabled NO "$@"
}
test_ios() { # name, -only-testing arguments...
  name=$1; shift
  id=$(xcrun simctl create "Crib check $$ $name" "${CRIB_CHECK_DEVICE:-iPhone 18 Pro}" 2>/dev/null)
  simulators="$simulators $id"
  start "$name" xcode -destination "platform=iOS Simulator,id=$id" \
    -resultBundlePath "$logs/$name.xcresult" "$@" test-without-building
}

start swift swift test
start worker worker
start ios-build xcode -destination 'generic/platform=iOS Simulator' build-for-testing
finish
[ -z "$failed" ] || exit 1

# Alone: some unit tests are timing-sensitive and fail on an overloaded Mac.
test_ios ios-unit -only-testing:BabyCryMonitorTests
finish
if [ -n "$ui" ]; then
  tests=ios/BabyCryMonitorUITests/OnboardingUITests.swift
  for part in 0 1; do
    # Test names contain no spaces, so word splitting is safe.
    test_ios "ios-ui-$part" $(sed -n 's/.*func \(test[A-Za-z0-9_]*\)().*/\1/p' "$tests" |
      awk -v part="$part" 'NR % 2 == part { print "-only-testing:BabyCryMonitorUITests/OnboardingUITests/" $0 }')
  done
  finish
fi
[ -z "$failed" ] || exit 1
echo 'All checks passed.'
