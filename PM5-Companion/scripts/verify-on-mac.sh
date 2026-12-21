#!/usr/bin/env bash
# Compile both Apple targets and retain the exact commands, logs and source hashes.
# UI automation installs and launches isolated DEBUG fixtures; no Bluetooth / RF hardware is exercised.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo 'BLOCKED: Xcode and the iOS SDK are required for app compilation.' >&2
  echo 'Run swift test separately for portable core tests; that is not an iOS build.' >&2
  exit 2
fi
report_dir="${1:-verification-results/$(date -u +%Y%m%dT%H%M%SZ)}"
if [ -e "$report_dir" ]; then
  echo "Use a new report directory (already exists): $report_dir" >&2
  exit 2
fi
mkdir -p "$report_dir" || exit 2
report_dir="$(cd "$report_dir" && pwd)"
status_file="$report_dir/checks.tsv"
: > "$status_file"
failed=0

run_check() {
  local name="$1"
  shift
  local code
  printf '\n== %s ==\n' "$name"
  printf '%q ' "$@" > "$report_dir/$name.command.txt"
  printf '\n' >> "$report_dir/$name.command.txt"
  if "$@" 2>&1 | tee "$report_dir/$name.log"; then
    code=0
  else
    code=$?
    failed=1
  fi
  printf '%s\t%s\n' "$name" "$code" >> "$status_file"
}

run_check xcode-version xcodebuild -version
run_check swift-version xcrun swift --version
run_check source-project-consistency python3 scripts/verify-project.py
run_check project-plist plutil -lint Proxmark5.xcodeproj/project.pbxproj Proxmark5/Resources/Info.plist
run_check project-settings xcodebuild -list -json -project Proxmark5.xcodeproj
run_check companion-python-tests python3 -m unittest discover -s scripts -p 'test_*.py'
run_check core-tests xcrun swift test --xunit-output "$report_dir/core-tests.xml"
run_check simulator-build xcodebuild -project Proxmark5.xcodeproj -scheme Proxmark5 \
  -configuration Debug -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$report_dir/DerivedData-simulator" \
  -resultBundlePath "$report_dir/simulator-build.xcresult" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
# Select an installed, available iPhone runtime instead of assuming the newest SDK runtime exists.
run_check simulator-selection python3 scripts/select-ios-simulator.py
simulator_udid="$(tail -n 1 "$report_dir/simulator-selection.log")"
if [[ "$simulator_udid" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
  run_check simulator-tests xcodebuild -project Proxmark5.xcodeproj -scheme Proxmark5 \
    -configuration Debug -destination "platform=iOS Simulator,id=$simulator_udid" \
    -collect-test-diagnostics never \
    -derivedDataPath "$report_dir/DerivedData-simulator" \
    -resultBundlePath "$report_dir/simulator-tests.xcresult" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO test
else
  failed=1
fi
run_check device-build xcodebuild -project Proxmark5.xcodeproj -scheme Proxmark5 \
  -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$report_dir/DerivedData-device" \
  -resultBundlePath "$report_dir/device-build.xcresult" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# A report-writer failure must not discard the accumulated check results.
python3 scripts/write-verification-report.py "$report_dir" || failed=1
echo "Verification report: $report_dir/report.json"
echo 'No physical PM5, radio, BLE or Wi-Fi verification is performed by this script.'
exit "$failed"
