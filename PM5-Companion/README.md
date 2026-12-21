# PM5 Companion 1.0.0 (build 10) — release candidate

Native SwiftUI iPhone controller for an RRG Proxmark5 with ESP32-C2 BWM. Normal operation is directly **iPhone ↔ PM5**, through BLE service `AE86` / characteristic `AE88` or private-network TCP, normally port `18888`. BLE can provision the BWM's Wi-Fi connection. No computer or cloud relay is required during normal use.

**Local development release, not an App Store distribution.** The Mac verifier covers Swift and Python regressions, the iOS simulator UI, and unsigned iOS Simulator Debug and device Release builds. Simulator measurements and firmware transfers use injected transports. USB diagnostics do not establish iPhone BLE/Wi-Fi, RF, biometric or OTA behavior. See [the protocol audit](PROTOCOL_AUDIT.md) for scope.

## Firmware compatibility

RF controls require PM5 identification, a valid 18-byte capability protocol v13 response, a verified ping, and successful setup of a 10-second HF inactivity timeout. Individual operations also check their feature flags. Ordinary scanning remains capability-based. The antenna tools and RGB control additionally require the reviewed `gc1dc5df9e` OS; LF tuning and the combined sweep require LF support. Unknown capability versions remain disabled until explicitly supported.

The [2026-12-20 source manifest](../PM5-Updates/upstream.json) pins RRG proxmark3 **`c1dc5df9eac4fdaccd33ff6cf7d446d8097d3cf9`** and RRG BWM **`2d08d92eff6164a26fe8dfbfe83984e669643480`**. Capability v13 retains the 4064-byte PM5 ceiling and the 2048-byte FPC/BWM ceiling; the app uses the limit the device advertises.

BWM updates require exactly one PM5 OS line containing the reviewed `gc1dc5df9e` or `g85287c5ae` token. A short or bare hash, a bootrom-only match, or a dirty or unclean label cannot unlock OTA. The upstream Makefile suffix `-suspect` is accepted. Reading BWM diagnostics and PM5 power saving requires `gc1dc5df9e` on the OS line. Older firmware can turn power saving on in response to a read. Wireless OS updates check the **bootrom** line separately and accept only `gc1dc5df9e` there. Labels and capabilities do not authenticate a device or an image.

## Features and limits

| Area | Implemented behavior | Limits |
|---|---|---|
| BLE and Wi-Fi | Bounded connection/write deadlines, serialized writes, BLE backpressure, stale-callback guards, BLE-to-Wi-Fi setup and status | Foreground operation; no background reconnect. TCP accepts private literal IPv4 addresses. Actual adapters need iPhone testing. |
| Device health | Refresh live version, capabilities, ping latency, BWM and battery information. Compare firmware with the reviewed set and view local update history. | No online update check. Reports are grouped by observed endpoint, not a hardware identity. A changed or invalid capability response requires reconnection. |
| Antenna & lights | Measure LF and HF, inspect the LF resonance curve, save a baseline, monitor live voltage and control the RGB indicator. | Use a supported, reviewed PM5 and keep it nearby. Measurements energize the field. Release RGB control to return to the power indication. |
| Field inventory | Continuously check supported HF-A and ISO 15693 tags, distinguish repeated identifiers, find a saved tag, reconcile a session against the vault and export CSV. | Present one tag at a time. Recognition is an estimate, not proof of identity, capacity or authorization. Session history is separate from saved vault records. |
| BWM settings | Read diagnostics, change power saving and Wi-Fi modem sleep, pause or resume charging | Settings depend on firmware support. PM5 power saving resets at restart; the charging override is temporary. |
| BWM firmware update | Checks the ESP32-C2 application header and uploads acknowledged chunks over Wi-Fi only | Requires a reviewed PM5 OS and BWM. Only a rejected first oversized write can fall back to 240-byte chunks. Reconnect and read the BWM version after restart. |
| PM5 OS update | Checks a reviewed `fullimage.elf`, writes the OS over Wi-Fi or Bluetooth and compares bootloader checksums | Requires a reviewed bootrom and a BWM-enabled PM5. Never writes the bootrom, FPGA or BWM. Keep power connected. |
| Command stream | One request at a time; nonce ping; response and write completion must both arrive; timeout/cancellation closes an uncertain stream | The firmware has no request IDs. Reconnect after loss of synchronization. |
| Scanning | HF-A UID/ATQA/SAK/ATS, ISO15693 inventory/system information, LF EM410x monitoring and detection feedback | **Identify until a tag is found** tries supported HF-A and ISO15693 probes for up to 60 seconds. **Stop looking** takes effect between requests. |
| Memory | Type 2 and addressed ISO15693 reads; strict NDEF decoding; backup before every attempted write and readback afterward | Type 2 writes limited to validated unlocked static user pages **4–15**. No dynamic lock/configuration writes or protected-sector authentication. ISO15693 extended layouts are rejected. |
| Emulation | HF-A simulation with the pinned 69-byte command layout; correct completion opcode; ordered Stop then fresh ping | Uses the PM5's **existing emulator memory**. No memory-image upload or secure-card reproduction. All-zero UIDs are rejected because firmware can substitute the stored UID. |
| Trace | Bounded BigBuf transfer with receipt/coverage checks; strict record parsing; parity preserved; HF-A timing, gaps, command candidates and selective CRC-A checks | Imports require an explicit HF-A interpretation. Raw records do not identify the protocol. Unknown, tag, and protected traffic remain unclassified; no decryption or parity validation. |
| Vault | Collections, labels, notes, attached photos, memory inspection and byte comparison, password-protected backup and restore. Existing records load without migration. | 1 MiB per dump/trace, 8 MiB total dump bytes, 512 dumps, 2,048 saved tags. File, photo and metadata budgets also apply. Unreadable stores cannot be silently overwritten. |

### Working with the new tools

- **Device → Device tools:** refresh the dashboard before diagnosing a device. Battery runtime is an estimate from gauge readings, not a measured endurance test. Inspect the antenna sweep without nearby tags. The LF sweep and the separate 134 kHz reading need not peak at the same voltage. End live tuning with **Stop**; if the connection is lost, use the PM5’s physical stop or power controls immediately. A disconnected phone cannot guarantee field shutdown.
- **Scan → Inventory:** start a session explicitly. Stop finishes an in-flight request before cleanup. Save selected observations to the vault; clearing scan history and deleting vault entries are separate actions. Treat CSV files as sensitive.
- **Vault:** search by label, collection, notes, dump name, family or UID. UID searches ignore spaces, colons and dashes. Deleting a filtered result acts on that record, not its position in the full list. Edit an entry to add a collection or a photo. Inspect a dump to compare it with a second snapshot; differences include bytes present on only one side.
- **Encrypted backup:** use a unique passphrase and keep it separately. There is no password recovery. The backup contains saved tags and dumps, including annotations and photos, not the RF/firmware recovery journal or scan history. Restore adds new records; local records win conflicts. If one vault commits and another cannot be written, resolve the storage error and retry the same file. A plain JSON or raw export is not an encrypted backup.
- **Require Face ID or passcode** is off by default. Enable it in Vault to lock all tabs on launch and when entering the background. iOS handles authentication and fallback to the device passcode. This is an access gate, not a second encryption layer for existing files. It cannot protect exports that have left Companion.
- **Reconnect automatically** is opt-in. While foregrounded, Companion tries the same Bluetooth identifier or private address and port once after an unexpected idle drop or a successful firmware restart. It repeats the handshake and checks pending versions. Cancel it in Device. Manual disconnect, backgrounding, an interrupted update or an uncertain RF shutdown requires manual recovery. It never retries an upload or resumes scanning. An endpoint can be reassigned: only enable this on a trusted network.

The vault uses iOS complete file protection and excludes new stored files from future backups. Existing backups cannot be retroactively erased. Files exports leave the app's storage policy. Shared diagnostics redact common identifiers and credentials; local logs and raw dumps can contain tag data.

When the app enters the background during a normal session it disables new device commands and attempts ordered Stop, field-off and a fresh ping within three seconds, then closes the link. It never sends those RF cleanup commands to the bootloader. Returning to the app requires reconnecting; interrupted RF operations never resume automatically. A lost RF link or expired cleanup leaves a persistent **RF shutdown unconfirmed** message. Reconnection sends recovery controls and repeats firmware, capability and timeout checks before enabling RF. A ping confirms command responsiveness, not measured RF silence.

Stock BWM BLE provisioning and TCP do not provide application-level peer authentication or encryption. Use a trusted lab network and temporary Wi-Fi credentials. The app does not save Wi-Fi credentials in preferences or include them in diagnostics; the BWM firmware controls its own credential storage.

For continuous LF monitoring, sniffing and emulation, Stop sends BREAK_LOOP and field-off, then verifies a fresh ping. Inventory and hands-free identification finish their current request first. Live tuning requests OFF on Stop or after 20 seconds, and its baselines last only for the connection. A ping is evidence of a responsive command loop, **not measured RF shutdown**. The HF inactivity timeout does not guarantee termination of every long-running RF routine. If the link is lost during RF activity or Stop fails, use the PM5's physical stop/power controls.

Every tab and pushed tool keeps a connection and RF status strip visible while scrolling. It shows the last valid battery reading, low charge and recovery blocks. **Stop** is available across tabs for live tuning, inventory, hands-free identification, LF monitoring, HF sniffing and HF emulation. Finite reads/writes and firmware uploads do not expose a Stop button. Large accessibility text places the controls below the status.

## Build and install

Use a Mac with full Xcode and the iOS SDK installed, Python 3, and an iPhone running iOS 17 or later:

```bash
cd PM5-Companion
bash scripts/verify-on-mac.sh
```

The script runs Swift and Python tests, verifies project membership, builds unsigned **iOS Simulator Debug** and **iOS device Release** targets, and executes session, dashboard, tuning, inventory, vault and recovery UI tests on an available iPhone simulator. It retains commands, logs, XCResult bundles, the selected simulator ID, and monorepo-relative source digests. Install an iOS 17-or-later simulator runtime in Xcode; set `SIMULATOR_UDID` to select a specific available iPhone. It fails explicitly when Xcode or a matching simulator is unavailable. Optional simulator diagnostic collection is disabled to avoid an observed Xcode post-test hang; normal test logs and result bundles are retained. The [root iOS workflow](../.github/workflows/ios-ci.yml) runs the same checks.

Open `Proxmark5.xcodeproj`, select the Proxmark5 target, choose your development team, and replace `com.example.PM5Companion` with your bundle ID. Select your iPhone and run. Approve Bluetooth and Local Network access when requested. The project is already generated; `python3 generate_xcode_project.py` regenerates it using Apple’s `plutil` on macOS while preserving existing project-level and target-level Debug and Release signing settings, including your team, bundle ID, profiles, identities, and SDK-specific overrides. It stops without overwriting an unreadable project or a project using unsupported `.xcconfig` base configurations. Generation and verification require macOS. `python3 scripts/verify-project.py` checks project structure and source membership without changing files; Xcode formatting changes are accepted.

Connect through the Device tab. While connection or service discovery is in progress, peer selection and transport switching stay locked to that attempt; use Cancel connection to start over. Check version, capabilities, ping, battery and BLE policy before using RF operations. For Wi-Fi, configure a trusted 2.4 GHz network over BLE, copy the assigned IP, disconnect BLE, select Wi-Fi, and connect to the BWM TCP service. Use owned disposable tags for initial write and emulation checks.

While connected over Bluetooth, **Use current Wi-Fi** fills the setup network name from your iPhone. iOS requires When In Use location authorization with Precise Location enabled and the Access Wi-Fi Information entitlement. Permission is requested only when you tap the button; the app does not request location coordinates. Enter or paste the password yourself. If access is denied or no network is available, enter the name manually. Selecting a different network clears the previous password. The router must offer that network on 2.4 GHz, even if your phone uses 5 GHz. Starting Wi-Fi reconfiguration clears the previously observed status/address. A firmware-reported setup error is retained while the app requests current status; unavailable status never reuses the prior lease. Address handoff is disabled while a device operation is running.

### Local release and Mac handoff

From the repository root, choose a new verification directory and a new output directory. The package step uses the unsigned **device** build from that verification run, not a simulator app or the signed build installed on a phone.

```bash
mkdir -p PM5-Companion/verification-results
work=$(mktemp -d "$PWD/PM5-Companion/verification-results/release.XXXXXXXX") || exit 1
bash PM5-Companion/scripts/verify-on-mac.sh "$work/verification" &&
  bash PM5-Companion/scripts/package-release.sh --verification-dir "$work/verification" --output "$work/package" &&
  (cd "$work/package" && shasum -a 256 -c SHA256SUMS)
```

Keep the archive, manifest and checksums together. The checksums detect changed bytes; they do not establish publisher identity. The unsigned archive cannot be installed as-is. For an in-place development update, keep the same bundle ID and signing team. Do not uninstall the prior app if you need its vault.

Use [PM5 Desktop](../PM5-Desktop/README.md) to inspect Companion JSON exports offline or prepare trusted firmware for transfer via Files. Disconnect the other client before starting USB operations. Transferring a file does not install firmware. After installing Companion, verify the existing vault opens, test lock and foregrounding, and check the Device report over each intended transport before enabling automatic reconnection. A USB sweep does not test the iPhone radio link.

### Update the PM5 operating system

1. Build the reviewed PM5 firmware with [PM5-Updates](../PM5-Updates/README.md). If the PM5 has an older bootrom, first follow the USB instructions for `flash-bootrom`, then `flash-pm5`. The iPhone cannot perform that initial bootrom upgrade.
2. In `PM5-Updates`, run `./update.py export-os`. Copy **`state/wireless/fullimage.elf`** to Files, not the raw USB image. The export records that the prepared build includes BWM support. Base-only builds would disable wireless access.
3. Connect over Wi-Fi or Bluetooth. In **Device → PM5 OS update**, choose the exported file and compare the displayed OS SHA-256 with `./update.py status` on your Mac. The digest covers the original OS image, not the export metadata. Only use a trusted build: the checks are not a publisher signature.
4. Charge to at least 50% or connect USB power. Confirm **Update PM5 OS**, keep the PM5 powered and nearby, and leave the app open. The app saves the bootloader's checksum result before requesting a restart. If the OS was verified but restart was not confirmed, reconnect to check the running OS label, build time and source hash. Restart manually only if the verified PM5 is still in bootloader mode. Check FPGA and BWM versions separately from a Mac.

**Interrupted while writing?** Keep the PM5 powered. With the app disconnected, select the reviewed image and use **Retry interrupted update** on the same device. The endpoint is not proof of identity. Dismissing the record does not repair the OS. If the PM5 lost power and will not start, hold the button for about four seconds while plugging in the USB port next to it, then use `./update.py flash-pm5` on the Mac.

### Update the BWM

To update the **BWM wireless module**, connect over Wi-Fi, scroll to **BWM firmware update**, choose a trusted ESP32-C2 application `.bin` from Files, and confirm installation. This app supports BWM updates over Wi-Fi only. Keep stable device power and the app in the foreground; it prevents automatic screen locking while uploading. The 4 MiB import limit and image/chip/app-descriptor header checks reject obvious incompatible files, not untrusted publishers. After acknowledged finalization the app requests a PM5 hardware reset. If the final acknowledgement is lost, the outcome is unknown and the app does not send a reset on that stream. The old BWM version may still be running until restart: manually restart the PM5, reconnect, and select **Read BWM version** before retrying. An interrupted upload must restart from the beginning.

OTA verification keeps an immutable record of the uploaded filename, image version, SHA-256 fingerprint and observed Wi-Fi endpoint, independent of the next selected file. Reading another endpoint cannot verify that record. A matching version is reported explicitly as a **reported-version match**, not an installed-image byte check or hardware authentication. A protected, bounded recovery journal retains OTA attempts, finalization intent, acknowledgement and version-check status across disconnects, file selection and app relaunch. RF recovery markers are committed before activation. Manual disconnect and background closure use bounded Stop/field-off/fresh-ping cleanup and clear only the matching marker token. The Device tab can resolve one unreachable endpoint record after explicit physical-stop acknowledgement; fresh device validation is then required before commands resume. The 16-record limit produces an actionable capacity error without marking a readable journal corrupt. Recovery data loads before device commands. Unreadable journals remain blocked until reload succeeds; corrupt journals can be preserved in quarantine and explicitly replaced through the recovery sheet. Unlock/foreground notifications retry failed local storage together.

## Diagnostics and verification

Trace chunks mutate the owned assembler in place. Decoding and HF-A interpretation run on a separate actor with cooperative cancellation. New analysis, connection changes and backgrounding cancel obsolete work; task generations prevent late results or errors from replacing newer traces. Advanced shows processing progress and a cancellation action.

PM5 diagnostic messages now also appear in Xcode's console under the `Device` category, sanitized using the same redactor as shared diagnostics. The in-app local log remains complete.

Portable tests are separate from the iOS build:

```bash
swift test
# Swift 6.0.3 Linux host used for this delivery:
swift test -j 1 --disable-swift-testing
```

The second command is a historical workaround for a Swift 6.0.3 Linux runner crash. It skips the current Swift Testing suites, including firmware-upload and protocol-compatibility tests; use the default command for full coverage.

SwiftPM and the generated Xcode scheme split the work: on macOS 14 or later, `swift test` runs the portable core suites and real view-model orchestration tests with injected transports and temporary vault files. The Xcode scheme runs the app and simulator UI tests. Linux runs the portable core suites. The Mac verifier also covers Python project generation and release packaging. None of these tests exercises live radio delivery or connects to PM5 hardware.

Vault reads, commits, imports and JSON export preparation run on a serialized storage actor. The Vault tab shows progress while storage is working. Device writes wait for the protected backup commit, then recheck cancellation and connection identity before sending a destructive command. Failed vault loads are shown as soon as asynchronous startup completes and remain visible in the Vault tab. Use **Retry loading vaults** for transient access errors. **Recover damaged vault…** inspects readable corrupt files, offers original evidence export, and requires explicit acknowledgement before preserving the original in protected storage and replacing only the selected vault with an empty collection. The other vault stays intact. Evidence selection survives replacement failures and relaunch. Recovery preserves the original whole regardless of size (quarantine moves the file); evidence export stays bounded to 16 MiB, with eight preserved originals per vault and no automatic deletion. The app also retries failed loads when protected data becomes available or the app becomes active; healthy vaults keep their current contents. Unreadable vault files stay protected against replacement. Capacity or candidate-validation rejections leave healthy vaults usable, so old records can be deleted immediately.

See [the release notes](RELEASE_NOTES.md) for changes. This is an independent, unofficial app.

The Memory preview publishes a saved artifact together with its decoded NDEF. A failed read/save leaves the previous pair intact; pre-write backups, trace downloads and imported artifacts clear the previous decode.
