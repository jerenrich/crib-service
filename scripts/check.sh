#!/bin/sh
# Runs every automated check, with independent parts in parallel.
# --ui also runs the slower iOS UI tests, split across two simulators.
# --only builds the app and runs just the named iOS unit or UI tests. Name a
# class, a test, or Class/test.
# Only one run at a time on this Mac: overlapping runs overload it and make
# timing-sensitive tests fail. Runs from other worktrees wait their turn.
set -eu
cd "$(dirname "$0")/.."

usage() { echo 'Usage: scripts/check.sh [--ui | --only TEST...]' >&2; exit 2; }
list_tests() { # prints Target/Class/test for every iOS test
  for target in BabyCryMonitorTests BabyCryMonitorUITests; do
    awk -v target="$target" '
      /^(@MainActor )?(final )?(class|extension) [A-Za-z0-9_]+/ {
        match($0, /(class|extension) [A-Za-z0-9_]+/)
        split(substr($0, RSTART, RLENGTH), words, " "); class = words[2]
      }
      match($0, /func test[A-Za-z0-9_]*\(\)/) {
        print target "/" class "/" substr($0, RSTART + 5, RLENGTH - 7)
      }' "ios/$target"/*.swift
  done
}

ui= only=
case "${1-}" in
  '') ;;
  --ui) [ $# -eq 1 ] || usage; ui=1 ;;
  --only)
    shift
    [ $# -gt 0 ] || usage
    # Xcode passes a run that matches no tests, so reject unknown names here.
    for name in "$@"; do
      found=$(list_tests | awk -F/ -v name="$name" '
        name == $2 || name == $1 "/" $2 { print "-only-testing:" $1 "/" $2 }
        name == $3 || name == $2 "/" $3 || name == $0 { print "-only-testing:" $0 }' | sort -u)
      [ -n "$found" ] || { echo "No iOS test or test class is named $name." >&2; exit 2; }
      only="$only $found"
    done ;;
  *) usage ;;
esac

logs=.build/check-logs
simulators=
jobs=
waiter=
cleanup() {
  [ -z "$waiter" ] || kill "$waiter" 2>/dev/null || true
  # Each job is a process group, so this also stops xcodebuild and npm.
  for job in $jobs; do kill -TERM -- "-${job#*:}" 2>/dev/null || true; done
  for id in $simulators; do simctl shutdown "$id" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# The system releases the lock once this process and its job watchers end,
# however they end. Other child processes close descriptor 9, so that a
# leftover helper cannot keep the lock.
lock="$HOME/Library/Caches/crib-service/check.lock"
mkdir -p "$(dirname "$lock")"
exec 9>>"$lock"
if ! lockf -s -t 0 9; then
  echo "Waiting for another check to finish: $(cat "$lock")"
  lockf -s 9 &
  waiter=$!
  seconds=0
  while kill -0 "$waiter" 2>/dev/null; do
    sleep 1
    seconds=$((seconds + 1))
    [ $((seconds % 60)) -ne 0 ] || echo "Still waiting after $((seconds / 60)) min: $(cat "$lock")"
  done
  wait "$waiter"
  waiter=
fi
echo "$PWD (process $$, started $(date +%H:%M))" >"$lock"

rm -rf "$logs"
mkdir -p "$logs"

start() { # name, command...
  name=$1; shift
  echo "Running: $name (log: $logs/$name.log)"
  set -m # Gives the job its own process group.
  "$@" >"$logs/$name.log" 2>&1 </dev/null 9>&- &
  job=$!
  watch_job "$job" >/dev/null 2>&1 </dev/null &
  set +m
  jobs="$jobs $name:$job"
}
# Holds the lock until the job has ended, and stops the job if this script is
# killed. Otherwise the next run would overlap with what the job left running.
watch_job() { # process group
  while kill -0 -- "-$1" && kill -0 $$; do sleep 1; done
  kill -TERM -- "-$1" || return 0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    kill -0 -- "-$1" || return 0
  done
  kill -KILL -- "-$1"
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

simctl() { xcrun simctl "$@" 9>&-; }
# Simulators are kept between runs, because the first boot of a new one is slow.
simulator() { # number; prints its ID, creating it if needed
  device=${CRIB_CHECK_DEVICE:-iPhone 18 Pro}
  simctl list -j | python3 -c '
import json, sys
name, device = sys.argv[1:]
data = json.load(sys.stdin)
runtimes = [r for r in data["runtimes"] if r["isAvailable"] and r.get("platform") == "iOS"
            and any(d["name"] == device for d in r["supportedDeviceTypes"])]
if not runtimes: sys.exit("No installed iOS simulator runtime supports " + device + ".")
runtime = max(runtimes, key=lambda r: [int(n) for n in r["version"].split(".")])["identifier"]
found = [d["udid"] for d in data["devices"].get(runtime, []) if d["name"] == name and d["isAvailable"]]
print(found[0] if found else "create " + runtime)' "Crib check $1 ($device)" "$device" | {
    read -r id runtime
    [ "$id" != create ] || id=$(simctl create "Crib check $1 ($device)" "$device" "$runtime")
    echo "$id"
  }
}
boot() { # simulator ID, seconds before giving up
  perl -e 'alarm shift; exec @ARGV' "$2" xcrun simctl bootstatus "$1" -b
}
# Never fails the run: test_on waits for the simulator again and can erase it.
boot_early() { boot "$1" 120 || echo 'Not ready yet. Its test job will wait for it.'; }
test_on() { # simulator ID, name, xcodebuild arguments...
  id=$1; name=$2; shift 2
  boot "$id" 300 || {
    echo 'The simulator did not start. Erasing it and trying once more.'
    simctl shutdown "$id" || true
    simctl erase "$id"
    boot "$id" 300
  }
  # Start each run without the app or the credentials an earlier run saved.
  for app in com.jordanerenrich.cribservice com.jordanerenrich.cribservice.BabyCryMonitorUITests.xctrunner; do
    simctl uninstall "$id" "$app" || true
  done
  simctl keychain "$id" reset
  # The time limit stops one stuck test from blocking every queued run.
  xcode -destination "platform=iOS Simulator,id=$id" \
    -resultBundlePath "$logs/$name.xcresult" \
    -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300 \
    "$@" test-without-building || {
    code=$?
    echo 'Erasing the simulator, in case it caused the failure.'
    simctl shutdown "$id" || true
    simctl erase "$id" || true
    return "$code"
  }
}

# How long each UI test last took on this Mac, as "Target/Class/test seconds".
times="$(dirname "$lock")/ui-test-times"
split_ui_tests() { # part (0 or 1); prints its share as xcodebuild arguments
  list_tests | python3 -c '
import statistics, sys
part, path = int(sys.argv[1]), sys.argv[2]
tests = [t for t in sys.stdin.read().split() if t.startswith("BabyCryMonitorUITests/")]
known = {}
try:
    for line in open(path):
        test, seconds = line.split()
        known[test] = float(seconds)
except (OSError, ValueError): pass  # Without usable times, tests just alternate.
typical = statistics.median(known.values()) if known else 1
# Longest first, each to the simulator with the least work so far.
load, share = [0, 0], [[], []]
for test in sorted(tests, key=lambda t: -known.get(t, typical)):
    i = load.index(min(load))
    load[i] += max(known.get(test, typical), 0.1); share[i].append(test)
# Without names, xcodebuild would run every test.
if not share[part]: sys.exit("No UI tests for simulator " + str(part + 1) + ".")
for test in share[part]: print("-only-testing:" + test)' "$1" "$times"
}
save_ui_times() {
  sed -nE "s/^Test Case '-\[([A-Za-z0-9_]+)\.([A-Za-z0-9_]+) ([A-Za-z0-9_]+)\]' passed \(([0-9.]+) seconds\).*/\1\/\2\/\3 \4/p" \
    "$logs"/ios-ui-*.log >"$times.new"
  [ -s "$times.new" ] || return 0
  # A test that did not pass this time keeps its earlier time.
  [ ! -f "$times" ] || awk 'NR == FNR { new[$1]; next } !($1 in new)' "$times.new" "$times" >>"$times.new"
  mv "$times.new" "$times"
}

first=$(simulator 1)
simulators=$first
if [ -n "$ui" ]; then
  second=$(simulator 2)
  simulators="$first $second"
fi
# A run that was killed may have left tests running on them.
for id in $simulators; do simctl shutdown "$id" >/dev/null 2>&1 || true; done

if [ -z "$only" ]; then
  start swift swift test
  start worker worker
fi
# During the build, because booting beside the unit tests could disturb them.
[ -z "$ui" ] || start boot-2 boot_early "$second"
start ios-build xcode -destination 'generic/platform=iOS Simulator' build-for-testing
finish
[ -z "$failed" ] || exit 1

# Test names contain no spaces, so word splitting is safe below.
if [ -n "$only" ]; then
  start ios-only test_on "$first" ios-only $only
  finish
  [ -z "$failed" ] || exit 1
  echo 'The named tests passed. Run scripts/check.sh before opening a PR.'
  exit
fi

# Alone: some unit tests are timing-sensitive and fail on an overloaded Mac.
start ios-unit test_on "$first" ios-unit -only-testing:BabyCryMonitorTests
finish
if [ -n "$ui" ]; then
  tests_0=$(split_ui_tests 0)
  tests_1=$(split_ui_tests 1)
  start ios-ui-0 test_on "$first" ios-ui-0 $tests_0
  start ios-ui-1 test_on "$second" ios-ui-1 $tests_1
  finish
  save_ui_times || echo 'Could not save the UI test times.'
fi
[ -z "$failed" ] || exit 1
echo 'All checks passed.'
