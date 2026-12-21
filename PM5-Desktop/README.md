# PM5 Desktop

PM5 Desktop is a native macOS 14+ workbench for inspecting a USB-connected Proxmark5, preparing and applying local firmware, and comparing Companion JSON memory exports. It does not poll USB, connect to Wi-Fi or Bluetooth, run the updater at startup, or upload anything.

## Build and run

From the monorepo root, with Xcode or the Swift command-line tools installed:

```sh
swift test --package-path PM5-Desktop
bash PM5-Desktop/scripts/package-app.sh
open 'PM5-Desktop/.build/PM5 Desktop.app'
```

For an offline walkthrough using the sample USB, build, and memory data:

```sh
open -n 'PM5-Desktop/.build/PM5 Desktop.app' --args --demo
```

Updater controls are disabled in demo mode. Use `bash PM5-Desktop/scripts/package-app.sh /path/to/new-output-directory` to package another local copy. The command does not sign, notarize, or install the app.

## Use the dashboard

- **Choose Checkout**: select the root of your trusted PM5 monorepo on a local volume. Approving it does not run code. The app runs that checkout’s updater as your user only when you choose an updater action. Approval is not saved between launches.
- **Firmware builds**: refresh the local `status --json` records, build the OS from existing proxmark3 sources, or select the bundled BWM image. Follow [PM5-Updates setup](../PM5-Updates/README.md) for Python 3, the firmware toolchain and initial source preparation. Desktop uses the selected checkout’s `PM5-Updates` directory for sources, state and downloads; it does not inherit a terminal’s `PM5_UPDATES_HOME`. Install tools in the normal system or Homebrew locations.
- **USB device**: disconnect Companion, close other Proxmark clients, and stop terminal updaters. Refresh the USB ports, select one and read its firmware and battery information. The redacted report excludes the USB path, raw CLI output and memory files. Nothing is written to the device unless you confirm a staged update.
- **Staged update**: connect exactly one PM5 over USB. Generate a dry-run preview, review the port, planned stages and image digests, then confirm exclusive access. An update can write the OS, FPGA and BWM; it never writes the bootrom. If a BWM stage is planned, Desktop requires the running module to respond and show at least 50% charge. Desktop cannot determine whether another app is still connected, so leave other clients disconnected until the updater finishes. Keep the PM5 powered and connected, including through resets. If an update fails, check the device over USB before retrying.
- **Send to iPhone**: create a digest-checked wireless export of a reviewed, BWM-enabled OS. You can also include the prepared BWM image. Reveal each validated file in Finder and use Share → AirDrop. Companion still applies its own hardware and firmware checks before a wireless update.
- **Memory compare**: open up to two Companion JSON exports to inspect metadata, including the collection name when present. Page through the bytes and compare changed offsets, including mismatched lengths. Desktop keeps the loaded data in memory until you clear it or quit and does not alter the originals. Each export can contain up to 1 MiB of memory bytes. Embedded photos are not displayed or compared.
