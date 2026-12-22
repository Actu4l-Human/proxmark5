# PM5 1.5.0 (build 16) — 21 December 2026

Tags can now be used, copied and put back with far less hand work, on the iPhone and on the Mac.

- **Put a copy back on a tag.** Every write already saved the tag's memory first. A saved copy can now be written back to its tag, or its content to another tag of a different size. A single saved page goes only to the tag it came from.
- **Lock a tag for good.** An NTAG213, 215 or 216 can be made read-only permanently. The app checks the model first, refuses a tag whose password covers the lock pages, and can finish a lock that was interrupted.
- **Know what is on the PM5.** A found tag is named by model, with its memory size, whether it is locked or needs a password, and whether NXP's factory signature matches its UID. A missing match is a sign of a copy, not proof of one.
- **More kinds of cards.** ISO 14443-B, ST25TB or SRx, FeliCa and iCLASS or PicoPass cards are recognised, alongside DESFire and other smart cards. These are named, not read.
- **Write more kinds of tags.** Link, text, phone, email, map and Wi-Fi tags. iPhones ignore Wi-Fi tags; Android phones offer to join. Anyone who reads a Wi-Fi tag can see its password.
- **Copy a 125 kHz fob.** An EM410x or HID Prox ID can be written to a T5577 blank, then read back to check. The app refuses while the original still answers, and fobs that hold more than their ID.
- **Use the PM5 as a tag.** Type a link or text and a phone that touches the PM5 opens it, without a saved tag first. The PM5 uses a new random ID each time.
- **Open firmware directly on the iPhone.** A PM5 OS image or a module image that arrives by AirDrop or from Files opens in the app and asks before anything is selected. Tag exports keep their **Import** button in the Vault.
- **Mac: write a stack of tags.** A CSV or TSV file becomes a batch: each row goes onto its own tag, with a backup, a check and a results list you can export.
- **Mac: a tag library and more tools.** Keep reads and found IDs in a library, and open the automatic backups beside it. Measure the antenna, capture traffic between a reader and a card, and emulate a saved tag.
- **Mac: the official Proxmark client.** Five read-only commands of the client built by the updater, with hidden tag identifiers. After Stop or an error the PM5 is reset to idle.
- **Mac: news about firmware.** Once a day, with a trusted folder, the app asks GitHub whether newer reviewed firmware or a newer official release exists. It installs only reviewed firmware.

Earlier versions since 1.0.0:

- **1.4.0:** the redesigned Mac app. It uses a PM5 over USB to find, read and write tags, prepares firmware for the iPhone, compares tag memory and installs updates with each step shown.
- **1.3.0:** USB ports are found on Linux too, and the device checklist lists the checks still to be made on real hardware.
- **1.2.0:** writes beyond page 15 on NTAG213, 215 and 216; links and text written as a proper message; MIFARE Classic reads with one known key; a saved tag loaded into the PM5 emulator; watches for HID Prox, AWID and IO Prox.
- **1.1.0:** paged traces, a scan history of 100 sessions, a pasted OS digest check, antenna baselines kept across reconnects, a 2,000-line log, one reconnect on return, warnings that don't rely on colour, and on the Mac the toolchain and drift reports, a complete comparison, and a notice when USB devices change.
- **1.0.1:** a drift check that fails when sources were never fetched, clearer updater exits, cancelling safe Mac operations, and one version for both apps.

Not one of these tag features has been tried on a real tag yet. They are built against the reviewed firmware source and tested with a simulated PM5. Start with a spare NTAG and the [device checklist](DEVICE_CHECKLIST.md). Neither the console nor a typed command can recover keys: the Mac console has no typed commands at all.

---
# PM5 Companion 1.0.0 (build 10) — local release candidate

This build combines the 0.6–1.0 roadmap in one upgrade from 0.5.0. There are no intermediate installation steps.

- **Device:** inspect component versions, live health, battery trends and update history. Compare antenna measurements with a baseline, monitor live voltage and release the RGB indicator after use.
- **Scan:** collect multiple tags sequentially, flag repeats, find a saved tag and compare session history with the vault. Stop remains accessible when changing tabs or opening a tool.
- **Vault:** organize existing records with collections, notes and photos. Inspect memory and compare snapshots. Save a password-protected backup and restore new records without replacing conflicting local data.
- **Privacy and recovery:** the optional app lock uses iOS device authentication. Automatic reconnection is a separate opt-in foreground feature; it never repeats RF work or firmware writes. Bootrom and FPGA installation remain USB-only.
- **Mac:** use the local desktop dashboard for USB diagnostics, firmware handoff and memory comparison. Do not run two clients against the same device at once.

These changes do not require another firmware flash for a PM5 already running the reviewed firmware. Check the [guide](README.md) for hardware gates, RF safety, backup limits and verification scope.

# PM5 Companion 0.5.0 — 20 December 2026

- Update the PM5 OS over Wi-Fi or Bluetooth using the BWM-enabled `fullimage.elf` from `./update.py export-os`. The app verifies bootloader checksums before restart and supports retry after an interrupted write. An older bootrom must be updated over USB first. The wireless flow has been tested with a simulated bootloader, not a physical PM5.
- Accept the new BWM Wi-Fi status, flag UDP endpoints, negotiate Bluetooth write sizes, and speed up Wi-Fi BWM updates with a first-write fallback for older firmware.
- Add BWM diagnostics and power settings, hands-free HF identification, detection feedback, battery status and Vault search.

# PM5 upstream compatibility review — 27 November 2026

- Add the current reviewed PM5 OS revision to the Wi-Fi-only BWM update gate; keep normal operation capability-based and the earlier clean OS revision eligible.
- Explain that a lost END acknowledgement can leave the old BWM version running until restart. Recover manually and read the running version before retrying.
- Respect the declared version text length in the USB diagnostic so a trailing flash-size word is not displayed as text. Record the pinned PM5 and BWM source evidence separately from earlier hardware observations.

# Repository review fixes — 15 November 2026

- Retain captured data on vault-save failure: trace downloads and memory reads publish their capture before persistence and re-publish it if the vault refuses, so the in-memory copy survives with an explicit vault error.
- Resolve a BWM firmware attempt only when END was acknowledged: a reported version match during `.finalizing` no longer resolves the attempt, live and restored disconnect states share one projection, and acknowledging a newer upload retains an unresolved superseded receipt.
- Detect a deleted recovery journal as damage rather than a clean first run via a creation sentinel committed beside the journal's first write; journal/storage failures during RF start no longer tear down a healthy command session.
- Quarantine damaged vaults of any size by moving the original whole (evidence export stays bounded to 16 MiB), reuse an identical preserved archive instead of duplicating it, and make failed Stop retryable without disconnecting.
- Classify pre-write transport failures so they do not desynchronize the command stream, resynchronize the frame decoder past a corrupt length when a nested valid frame is buffered, and stop reporting desynchronization when nothing is in flight.
- Fail capability gating closed for commands the app never sends, anchor the EM410x ID parser so longer hex runs (EM410x XL) cannot yield wrong-ID suffixes, redact XL decimal aliases and more credential/MAC forms, and bound trace-session classification at a 1 s discontinuity.
- Hoist recovery sheets so a successful workflow cannot tear down its own presentation, correct the recovery-gate message and disabled states, render the complete local log with lazily sanitized sharing, and validate write inputs in the view.
- Remove dead code (`PM5Operations`, `PM5BWMNetwork.stop`, `autoOff`, `maximumBufferedBytes`, unreachable guards), delete the stale XcodeGen spec, move version literals into `MARKETING_VERSION`/`CURRENT_PROJECT_VERSION`, add `UILaunchScreen`, and refresh documentation counts and protocol wording.

# Session status strip — 23 October 2026

- Every tab shows a per-session status strip derived from connection and RF state: connection method, current operation, RF recovery warnings and a direct STOP control while RF is active. The strip never starts or stops work itself; its Device shortcut jumps to connection and recovery actions.

# Priority review fixes — 23 October 2026

- Lock pending BLE connection identity through connection and service discovery; allow explicit cancellation. A second peer selection cannot clear or write another device's RF recovery record.
- Accept bounded JSON exports including maximum-size slash-escaped base64 and valid metadata; keep raw imports capped at 1 MiB and preserve original capture dates with fresh local record IDs.
- Publish memory artifacts and their NDEF interpretation together after successful persistence. Backups and traces cannot display a previous tag's decode.
- Invalidate prior Wi-Fi status at reconfiguration, observe current status after a firmware setup rejection, retain the original error and disable address handoff during operations.
- Add regression coverage for each issue, including real BLE adapter/view-model integration, cancellation/retry, failed saves and import/export boundaries.

The earlier notes below describe the original source-review delivery. Current RF compatibility uses capability protocol v13 and per-feature flags; build suffixes do not gate RF. The separate BWM OTA policy still requires its reviewed OS revision. See README.md and the current verification report for current build/test status.

---

# PM5 Companion v0.4 — protocol and reliability update

22 October 2026. Development source candidate; iOS compilation and physical-device validation remain pending.

## Compatibility fixes

- Reviewed the implemented command subset against RRG commit `0b9597e8f3262a0b6f1f10fce2e60ad22b4ade16`.
- Decode packed capability v13 and gate RF on the matching OS line, PM5 flag and supported features. Bootrom-only matches and dirty/unclean/suspect OS strings are rejected.
- Accept the pinned NG CRC byte order, with the documented no-CRC placeholder; reject reversed CRCs. Bound incremental resynchronization and guard offset overflow.
- Decode exact battery and BLE metadata lengths; preserve unknown BLE policy fields instead of displaying false values.
- Bound Wi-Fi SSIDs to 32 UTF-8 bytes. Preserve the pinned Wi-Fi start/status response layouts.
- Correct ISO15693 block-size masking and TI addressed-write OPTION handling; reject unsupported optional layouts and mismatched UIDs.
- Handle HF-A simulation completion on `0x0610`; reject all-zero UIDs that firmware can replace from emulator memory.

## Reliability and memory handling

- Serialize request and transport lifecycles. Require both the reply and write completion, and ignore stale callbacks. Timeout, cancellation or failed transmission invalidates the command stream; reconnect is required.
- Add fresh ping challenges, bounded BLE/Wi-Fi connection and write deadlines, BLE backpressure, and exactly-once write completion.
- Order RF start, Stop, field-off and disconnect; protect new sessions from old async completion tasks. Configure the firmware's HF inactivity timeout at session setup.
- Require validated Type 2 capability/lock bytes and SAK before user-memory access. Restrict Type 2 writes to unlocked static pages 4–15; retain mandatory persisted backups and readback checks.
- Bound file reads before allocation, reject non-regular files, cap record counts/aggregate bytes, and avoid silent recovery by overwriting corrupt stores. Preserve existing data on failed migration/write; skip unchanged saves.
- Use bounded linear trace transfer bookkeeping and retain raw parity and full frame lengths. Reject conflicting chunks, holes, mismatched receipts and truncated records.

## Trace, NDEF and diagnostics

- Add HF-A timing, wrap-aware deltas, conservative gaps, saturation markers, command candidates and selective CRC-A validation. Keep unknown/protected traffic unclassified.
- Require explicit HF-A selection for imported traces. Keep imported interpretation separate from the device buffer's capture provenance.
- Validate NDEF message boundaries, chunk flags, TNF/length rules, UTF-8/UTF-16 text and URI records.
- Redact actual firmware EM TAG ID output, decimal aliases, separator-formatted UIDs, ANSI escapes and identifier-bearing filenames in shared diagnostics.
- Clarify that simulation uses current PM5 emulator memory; app memory-image upload is not implemented.

## Verification

- **89 XCTest cases passed, zero failures, process exit 0**, on Swift 6.0.3 Linux with `swift test -j 1 --disable-swift-testing`.
- App sources passed syntax parsing (19 files at that early Linux delivery; the app target now has 33). Generated Xcode project, scheme/source membership, property lists and build-script syntax checks passed.
- A supplemental Linux typecheck used temporary platform shims for the view model. It is not an Apple SDK check and those shims are not shipped.
- The Mac verification script now retains unsigned simulator/device build results, logs and source hashes; CI runs the same script. Neither iOS build nor CI was run here because Xcode is unavailable.
- **No physical iPhone, BLE, Wi-Fi, tag write, emulation, RF shutdown, or trace capture was verified.** Fixtures are source-derived/synthetic, not device captures. See the audit and handoff for remaining work.
