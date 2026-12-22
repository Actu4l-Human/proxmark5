# AGENTS.md

Canonical guidance for AI coding agents working in `proxmark5`.

## Repository Overview

`proxmark5` is a multi-project monorepo for working with the RRG Proxmark5 (including units equipped with the ESP32-C2 Bluetooth/Wi-Fi Module, BWM):

- **`PM5-Companion/`** — Native iOS 17+ SwiftUI controller app (`Proxmark5.xcodeproj` + SwiftPM `Package.swift` for portable core & macOS 14+ orchestration tests) communicating directly with a PM5 over BLE (`AE86`/`AE88`) or private-network TCP (`18888`).
- **`PM5-Desktop/`** — Native macOS 14+ SwiftPM application (`Package.swift`) for USB firmware verification/updates, HF/LF tag operations, preparing wireless firmware exports for the iPhone app, and comparing tag JSON dumps.
- **`PM5-Updates/`** — Python 3.9+ firmware source manager, drift auditor, builder, and USB flasher (`update.py`, `pm5usb.py`, and reviewed source pins in `upstream.json`) for official RRG `proxmark3` (PM5) and `Proxmark5_BWM_esp32` checkouts.
- **`PM5-Client/`** — Python 3 launcher (`pm5`) that auto-detects USB serial ports and invokes the matching desktop client built inside `PM5-Updates/sources/pm5/client/proxmark3`.

## Directory & File Map

```text
.github/workflows/
  ios-ci.yml                  macOS CI: runs PM5-Companion/scripts/verify-on-mac.sh
  pm5-tools.yml               macOS + Ubuntu CI: Python unit tests + PM5-Desktop swift test
  upstream-drift.yml          Scheduled/manual upstream firmware drift check
PM5-Companion/
  Package.swift               SwiftPM package for portable core & macOS unit tests
  Proxmark5.xcodeproj/        Generated Xcode project for iOS app & simulator UI tests
  generate_xcode_project.py   macOS plutil-based Xcode project generator (preserves signing)
  Proxmark5/                  iOS app & core Swift sources
  Tests/                      Swift unit and UI test suites
  scripts/
    verify-on-mac.sh          End-to-end macOS verifier (Swift/Python tests + iOS builds + UI tests)
    verify-project.py         Read-only Xcode project membership and structure check
    package-release.sh        Packages unsigned device build + manifest + SHA256SUMS
  PROTOCOL_AUDIT.md           Reviewed firmware protocol compatibility scope
  DEVICE_CHECKLIST.md         Manual on-device hardware/RF checklist
  version.json                Version metadata
PM5-Desktop/
  Package.swift               macOS 14+ SwiftPM package
  Sources/                    PM5 Desktop app sources
  Tests/                      PM5 Desktop unit tests
  scripts/package-app.sh      Builds and ad-hoc signs 'PM5 Desktop.app' locally
PM5-Updates/
  update.py                   CLI for doctor, fetch, drift, build-pm5, bundled-bwm, status, export-os, apply, flash-*
  pm5usb.py                   Read-only USB serial discovery and PM5 capability/telemetry probes
  upstream.json               Reviewed RRG commit pins, file hashes, and app_reviewed_os list
  tests/                      Offline Python unittest suite (test_updater.py, test_drift.py, test_pm5usb.py)
PM5-Client/
  pm5                         USB-aware wrapper around the locally built proxmark3 client
  tests/                      Offline Python unittest suite (test_launcher.py)
```

## Verified Commands

Run from the repository root unless noted otherwise:

### Automated Test Suites (Offline, No Hardware Required)

```sh
# Python updater, drift, and USB probe unit tests (macOS / Linux)
python3 -m unittest discover -s PM5-Updates/tests -v

# Python desktop client launcher unit tests (macOS / Linux)
python3 -m unittest discover -s PM5-Client/tests -v

# PM5 Desktop SwiftPM tests (macOS 14+ with Xcode / Swift toolchain)
swift test --package-path PM5-Desktop

# PM5 Companion portable SwiftPM core tests
swift test --package-path PM5-Companion

# Read-only Xcode project membership check (macOS)
python3 PM5-Companion/scripts/verify-project.py

# Full iOS Companion verification (requires macOS, full Xcode, and iOS 17+ iPhone simulator)
bash PM5-Companion/scripts/verify-on-mac.sh
```

### Firmware Preparation & Local App Packaging (No Flashing)

```sh
./PM5-Updates/update.py doctor
./PM5-Updates/update.py fetch --reviewed
./PM5-Updates/update.py drift
./PM5-Updates/update.py build-pm5
./PM5-Updates/update.py bundled-bwm
./PM5-Updates/update.py status
./PM5-Client/pm5 --offline --incognito -c 'help'

# Package PM5 Desktop app bundle on macOS
bash PM5-Desktop/scripts/package-app.sh
```

## Architecture & Safety Guardrails

1. **Never flash hardware autonomously.** Do not execute `./PM5-Updates/update.py apply`, `flash-pm5`, `flash-bwm`, or `flash-bootrom` unless explicitly instructed by the user with physical hardware ready. Use `--dry-run` or unit tests to validate flashing logic offline.
2. **Keep reviewed firmware pins synchronized.** `PM5-Updates/upstream.json` (`app_reviewed_os` and audited file digests), `PM5-Companion/PROTOCOL_AUDIT.md`, and Companion's capability v13 / reviewed-OS gates must stay consistent. Never advance `upstream.json` pins without auditing protocol differences.
3. **Preserve Xcode signing configuration.** Do not hand-edit `PM5-Companion/Proxmark5.xcodeproj/project.pbxproj` carelessly. On macOS, use `python3 PM5-Companion/generate_xcode_project.py` (which preserves user team/bundle ID signing settings) and verify with `python3 PM5-Companion/scripts/verify-project.py`.
4. **Never commit build artifacts, firmware binaries, or tag dumps.** Keep `PM5-Updates/sources/`, `PM5-Updates/downloads/`, `PM5-Updates/state/`, `PM5-Companion/verification-results/`, `.build/`, and real RFID/NFC tag dumps or credentials out of git.
5. **Respect RF and transport safety invariants.** In `PM5-Companion` and `PM5-Desktop`, preserve serialized request handling, pre-write tag backups, bounded RF Stop/field-off cleanup on background/disconnect, and recovery-journal integrity.
