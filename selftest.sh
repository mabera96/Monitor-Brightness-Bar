#!/bin/bash
# Checks that BrightnessBar still works on this Mac. No screen visibly changes.
#   ./selftest.sh               run every check
#   ./selftest.sh --if-updated  run only if macOS changed since the last passing run
set -uo pipefail
cd "$(dirname "$0")"

STATE_DIR="$HOME/Library/Application Support/BrightnessBar"
STATE="$STATE_DIR/selftest-last-macos.txt"
current="$(sw_vers -productVersion) ($(sw_vers -buildVersion))"

if [[ "${1:-}" == "--if-updated" && -f "$STATE" && "$(cat "$STATE")" == "$current" ]]; then
  echo "NO CHANGE: macOS $current was already verified"
  exit 0
fi

echo "INFO  macOS $current (last verified: $(cat "$STATE" 2>/dev/null || echo never))"
failures=0
incomplete=0

# 1. The app still builds with the current SDK.
if build_log=$(./build.sh 2>&1); then
  echo "PASS  app builds"
else
  echo "FAIL  app build failed:"; echo "$build_log" | grep -E 'error' | head -10
  failures=$((failures + 1))
fi

# 2. System calls, DDC and key decoding.
work=$(mktemp -d)
if swiftc -O -swift-version 5 -parse-as-library Tests/SelfTest.swift Sources/Displays.swift Sources/Keys.swift \
     -o "$work/selftest" 2>"$work/err"; then
  "$work/selftest" > "$work/out"; rc=$?; cat "$work/out"; [[ $rc -eq 0 ]] || failures=$((failures + 1))
  grep -q 'checks skipped\|check skipped' "$work/out" && incomplete=1
else
  echo "FAIL  self-test did not compile:"; grep error "$work/err" | head -10
  failures=$((failures + 1))
fi
rm -rf "$work"

# 3. The installed app launches and stays up.
if [[ -d /Applications/BrightnessBar.app ]]; then
  open -g /Applications/BrightnessBar.app
  sleep 4
  if pgrep -x BrightnessBar >/dev/null; then
    echo "PASS  installed app is running"
    fallbacks=$(log show --last 2m --predicate 'subsystem == "com.mabera.BrightnessBar"' --style compact 2>/dev/null | grep -c 'did not answer DDC')
    [[ "$fallbacks" -gt 0 ]] && echo "WARN  app log: $fallbacks monitor(s) fell back to software dimming in the last 2 minutes"
  else
    echo "FAIL  installed app quit right after launch"
    failures=$((failures + 1))
  fi
else
  echo "WARN  /Applications/BrightnessBar.app not installed; launch check skipped"
fi

echo "MANUAL Brightness keys need Accessibility permission, which this script cannot check."
if [[ $failures -eq 0 && $incomplete -eq 1 ]]; then
  echo "OVERALL INCOMPLETE on macOS $current: some displays were not connected, so this version is not marked verified yet"
  exit 0
fi
if [[ $failures -eq 0 ]]; then
  mkdir -p "$STATE_DIR" && echo "$current" > "$STATE"
  echo "OVERALL PASS on macOS $current"
  exit 0
fi
echo "OVERALL FAIL on macOS $current ($failures failing step(s))"
exit 1
