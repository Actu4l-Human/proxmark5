# PM5 firmware updates

This folder maintains separate, official firmware sources for the **base PM5**
and the **BWM BLE/Wi-Fi add-on**. Run the commands from this directory.
Python 3.9+ is required. The [Companion app](../PM5-Companion/README.md) runs
independently of the updater.

For interactive desktop sessions, use `../PM5-Client/pm5`; see the
[local client README](../PM5-Client/README.md). It reuses this source checkout
and USB port detection without requiring a firmware update.

## First-time setup on macOS

Install Apple's command-line tools if needed (`xcode-select --install`), then
use the upstream macOS build prerequisites:

```sh
brew install readline qt gd pkgconfig coreutils openssl zlib
brew install RfidResearchGroup/proxmark3/arm-none-eabi-gcc
./update.py doctor
```

`doctor` checks required build executables, not every build library, and installs
nothing. It also reports the `gh` login status for CI downloads and the `idf.py`
version for local BWM builds; neither tool is required for the bundled image.
Missing optional tools or an invalid GitHub login do not make `doctor` fail.

## Fetch and prepare both firmwares

```sh
./update.py fetch --reviewed
./update.py drift
./update.py build-pm5
./update.py bundled-bwm
./update.py status
../PM5-Client/pm5 --offline --incognito -c 'help'
```

These commands do not flash hardware. The client help command opens no port.
`build-pm5` builds the PM5 firmware and matching client, enabling BWM support
by default. For a unit without the add-on, use `build-pm5 --base-only` and omit
BWM preparation and flashing. Switching configurations runs `make clean` before
rebuilding.

`fetch --reviewed` stops at the commits in [`upstream.json`](upstream.json)
without rolling existing checkouts back. Plain `fetch` advances to official
**master** (development firmware, not necessarily a stable release or reviewed
by this project). Fetch keeps the history and tags needed for the OS build
label and completes shallow checkouts. `prepare` is a no-flash shortcut that
uses **plain `fetch`**, builds the PM5 and selects the bundled BWM image. Choose
at most one of `--base-only`, `--ci-bwm` and `--local-bwm` to change that default.

`status` reports why an image is not ready and how to prepare it; for ready
images it includes the SHA-256. Use `status --json` for machine-readable output.
The PM5 `app_reviewed` field checks the build label against `app_reviewed_os`
in the manifest, which must agree with the app's review list. An unlisted build
is not blocked from USB flashing or normal use by this check, but the app does
not offer BWM updates on it.

### Export the PM5 OS for Companion

After `build-pm5`, run `./update.py export-os` and copy the printed file
(`state/wireless/fullimage.elf` by default) to the iPhone. Companion accepts
this copy, not the raw USB image. The exporter checks the prepared image and
requires BWM support. Compare the OS SHA-256 in the app with `./update.py status`;
it excludes the export metadata. Re-export after rebuilding. See the
[wireless update instructions](../PM5-Companion/README.md#update-the-pm5-operating-system)
for bootrom requirements and recovery.

### Audit changes from the reviewed commits

`drift` compares checkout commits with the manifest and exits nonzero if an
audited file changed or is missing. `--json` gives structured output;
`--remote` also queries current upstream master heads without advancing the
checkouts. Review differences against the [protocol audit](../PM5-Companion/PROTOCOL_AUDIT.md)
before using `drift --record`, which records both current checkout commits and
today's review date and refreshes file hashes and sizes. A checkout behind its
pin or on a divergent history cannot replace that pin. `drift --rehash` only
refreshes hashes and sizes at the already recorded commits. Neither option
updates `app_reviewed_os` or changes the app's allowlist.

### Choose a BWM image source

- `bundled-bwm` (default): uses the image in the PM5 source checkout. It needs
  neither a BWM source checkout nor a GitHub CLI login.
- `download-bwm` (`prepare --ci-bwm`): uses `gh` with a valid GitHub login
  (`gh auth login -h github.com`) to download the `proxmark5_bwm_master`
  artifact from a successful official workflow run on master for the exact
  fetched BWM commit. If no matching run or artifact is available, it stops
  rather than using an older image.
- `build-bwm` (`prepare --local-bwm`): builds from the fetched BWM checkout with
  ESP-IDF. Source the toolchain's `export.sh` first; the reference build uses
  **v5.5.2**.

All three require `proxmark5_ble_wifi_module.sha512.txt` next to
`proxmark5_ble_wifi_module.bin`. CI downloads keep both files. The updater
checks that they match during preparation and before flashing; the upstream
client refuses a missing sidecar.

## Apply updates over USB

Close other PM5 clients, including any Companion connection. Connect only the
intended PM5 using the USB connector next to its button (not the side connector).
On macOS and Linux, `./update.py ports` lists Proxmark USB serial ports by
vendor/product ID without opening the serial connection. Linux detection reads
`ttyACM*` interfaces in `/sys/class/tty`. IDs can be shared across Proxmark
models; port detection is not a hardware compatibility check.

**Automatic installation:** `./update.py apply` prompts once. It
requires exactly one detected Proxmark on the selected port, even with `--port`,
and redetects the port after each reboot. A failed check stops later writes.

1. Write the prepared PM5 OS, then verify it on the rediscovered port.
2. Unless `--no-fpga` was passed, compare the FPGA usercode to the bundled
   image. If different or unknown, upgrade the FPGA and check the new usercode.
3. If the OS supports BWM and a BWM image is ready, read the module version
   again. Skip a matching module. After an upload, require a matching running
   version, even if the client lost the final acknowledgement. `apply` retries
   the version check, not the upload, when that acknowledgement is missing.

**Manual installation:** Run these separately, waiting for the device to come
back after each flash. Omit `flash-bwm` if not updating the add-on.

```sh
./update.py flash-pm5
./update.py verify
./update.py flash-bwm
./update.py verify
```

For the manual commands, `verify`, and `device`, omitting `--port` or specifying
`--port auto` selects the sole detected Proxmark on macOS or Linux. If automatic
selection finds none or more than one, it stops. Use an explicit USB port, such
as `--port /dev/cu.usbmodemXXXX` or `--port /dev/ttyACM0`, to select a port
manually. Recheck the port if it changes on reboot.

`apply` and the flash commands write firmware only after a `FLASH` prompt
unless `--yes` is supplied. `--dry-run` prints the proposed client command(s)
without writing or prompting. With an explicit port, `apply --dry-run` does
not open USB or run device preflight. `flash-bwm --dry-run` **does** read the
connected device for preflight.

`flash-pm5` and `apply` disable the client's automatic BWM upgrade on OS writes
(`--no-bwm`). Unlike `apply`, `flash-pm5` lets the client perform the FPGA
upgrade on the original port unless you pass `--no-fpga`. Neither command
writes the bootrom.

Before a BWM write, the updater checks that the running PM5 OS reports PM5 and
BWM support, that the module reports a version, and that the battery reads at
least 50%. `--allow-low-battery` overrides only the battery check, including an
unreadable charge. `apply` skips the battery requirement if no BWM write is
needed. A failed BWM preflight does not undo earlier updates.
`./update.py device` reports the readings as JSON without the client.
The BWM upgrade uses `pm5 bwm upgrade` over USB with no added pacing by default;
manual `flash-bwm --delay <ms>` adds a nonnegative per-chunk delay if needed.

`verify` queries USB without the client. A failed nonce echo or a mismatch in
the OS line (label, build time and source hash) or PM5/BWM capabilities fails
with exit 1. The BWM version check accepts an exact match or the upstream
`-g<hash>` shorthand; a missing or mismatched BWM version is reported as `SKIP`,
not a failure. After a manual BWM flash, check for `PASS bwm-version` rather
than relying on the exit status alone. Reconnect USB and rerun `verify` if
needed. A version match is not proof of installed image bytes. Check the
Companion's connection and RF controls after updating.

## Bootrom, initial setup, and recovery

Bootrom changes are separate from routine updates. `flash-bootrom` writes the
bootrom over USB with both automatic FPGA and BWM upgrades disabled:

```sh
./update.py flash-bootrom
```

Follow the upstream PM5 guide before initial bootrom/fullimage installation:
remove the BWM for the first full flash, and enter boot mode by holding the
button while plugging in until LEDs B and D remain lit (about four seconds).
Recheck the serial port after reconnecting. Flash bootrom, unplug/re-enter boot
mode, then flash the fullimage. Reinstall the BWM as directed by the hardware
guide. This wrapper does not perform DFU recovery, battery gauge configuration,
or factory-header ESP flashing. The upstream guide describes these procedures;
a nonresponsive BWM cannot be recovered by OTA. Companion's wireless OS update
requires a reviewed bootrom and does not write the bootrom, FPGA or BWM.

## Files and checks

- `sources/pm5/`: official RRG proxmark3 repository, which includes PM5 support.
- `sources/bwm/`: official RRG Proxmark5_BWM_esp32 repository.
- `downloads/<commit>/`: BWM application image and sidecar from official CI.
- `state/`: source revisions, image/client checksums, and CI run provenance.
- `pm5usb.py`: read-only USB identification and telemetry for `device`, `verify`, `apply`, and BWM preflight.
- `tests/`: offline safety checks; run `python3 -m unittest discover -s tests -v`.

Fetch refuses dirty checkouts, unexpected remotes, non-master branches and
non-fast-forward merges. Preserve local changes yourself; it never resets them.
Flashing refuses images changed since preparation or sources updated since
preparation. Prepare the affected images again after fetching new commits.
Checksums detect mismatches; they are not publisher signatures. Source caches,
downloaded binaries and state are ignored by Git. Do not commit firmware
binaries into the iOS app.
Set `PM5_UPDATES_HOME` to keep sources, downloads and state in another folder,
so a git worktree can reuse what another checkout prepared.

## Official references

- [PM5 getting started and flashing](https://github.com/RfidResearchGroup/proxmark3/blob/master/doc/md/PM5_Start_Here/Getting_Started_With_PM5.md)
- [BWM commands and OTA](https://github.com/RfidResearchGroup/proxmark3/blob/master/doc/md/PM5_Start_Here/PM5-BWM-USAGE.md)
- [macOS build dependencies](https://github.com/RfidResearchGroup/proxmark3/blob/master/doc/md/Installation_Instructions/macOS-Homebrew-Installation-Instructions.md)
- [BWM firmware and hardware installation](https://github.com/RfidResearchGroup/Proxmark5_BWM_esp32)
- [Official BWM build workflow](https://github.com/RfidResearchGroup/Proxmark5_BWM_esp32/actions/workflows/esp-idf-build.yml)
