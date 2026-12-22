# PM5 Desktop

PM5 Desktop is a native macOS 14+ app for a Proxmark5 connected over USB. It checks and updates the firmware, finds, reads and writes tags, prepares firmware for the iPhone app, and compares tag memory. It does not use Bluetooth or Wi-Fi, and it never uploads anything. The only download it can start is the reviewed firmware sources, after you confirm it.

## Build and run

From the monorepo root, with Xcode or the Swift command-line tools installed:

```sh
swift test --package-path PM5-Desktop
bash PM5-Desktop/scripts/package-app.sh
open 'PM5-Desktop/.build/PM5 Desktop.app'
```

To try it without a PM5, using sample firmware data and a simulated device on the Tags page:

```sh
open -n 'PM5-Desktop/.build/PM5 Desktop.app' --args --demo
```

Use `bash PM5-Desktop/scripts/package-app.sh /path/to/new-output-directory` to package another copy. The script signs the app for use on the Mac that built it. It does not notarize or install it.

## The firmware folder

Checking, updating and preparing firmware use the updater in your PM5 project. Choose the project's main folder, the one that contains `PM5-Updates`, and trust it. Trusting it lets PM5 Desktop run that updater as you until you quit. The app remembers the folder but asks you to trust it again each time you open it. If the updater files change, it asks again.

The Tags and Memory pages work without a firmware folder.

## Pages

- **Device** compares what the PM5 runs with the firmware you prepared. **Check for Update** only reads. An update always writes the PM5 OS, then the FPGA and the Bluetooth/Wi-Fi module (BWM) if they differ. The app shows each step and the updater's log, and its window can't be closed until the update ends. It never writes the bootrom. If the module needs an update, it must answer and show at least 50% battery. **Verify Firmware** compares the versions the PM5 reports with the prepared ones.
- **Tags** uses the PM5 directly over USB:
  - Find NFC tags: ISO 14443-A and ISO 15693.
  - Watch for 125 kHz EM410x, HID Prox, AWID or IO Prox tags.
  - Read NFC Type 2 and ISO 15693 memory, or the MIFARE Classic sectors that a key you enter opens. It does not recover unknown keys.
  - Write a link or text to an NTAG213, 215 or 216. The app saves the tag's memory to `~/Library/Application Support/PM5 Desktop/Backups` first and reads the result back.
- **Firmware** shows what is prepared and builds what is missing. Install the [build tools](../PM5-Updates/README.md#first-time-setup-on-macos) first; **Check Tools** lists any that are missing. The first download is about 120 MB. **Send to your iPhone** checks the exported files, names them by version, and shares them with AirDrop or shows them in Finder. **Copy OS SHA-256** gives you the value to paste in the iPhone app.
- **Memory** compares two JSON files saved by the iPhone app or the Tags page. It shows links and text first, then the changed pages or sectors. Sectors that a key could not open are listed as not compared.

## Before you connect

Use one program at a time with a PM5. Disconnect the iPhone app, and close the Proxmark client and terminal updaters. While the Tags page is connected, the app holds the USB port, so other programs on the Mac can't open it. It can't tell whether the iPhone app is still connected.

If an update fails, keep the PM5 plugged in and use **Check for Update** again before retrying. See the [updater guide](../PM5-Updates/README.md) for bootrom updates and recovery.
