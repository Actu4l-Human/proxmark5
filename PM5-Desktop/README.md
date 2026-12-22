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

The Tags, Batch Write, Library, Compare, Antenna, Traffic and Emulate pages work without a firmware folder. Antenna, Traffic and Emulate need a reviewed PM5 OS.

## Pages

- **Device** compares what the PM5 runs with the firmware you prepared. **Check for Update** only reads. An update always writes the PM5 OS, then the FPGA and the Bluetooth/Wi-Fi module (BWM) if they differ. The app shows each step and the updater's log, and its window can't be closed until the update ends. It never writes the bootrom. If the module needs an update, it must answer and show at least 50% battery. **Verify Firmware** compares the versions the PM5 reports with the prepared ones.
- **Tags** uses the PM5 directly over USB:
  - Find a tag: NFC Type 2, MIFARE Classic, DESFire and other smart cards, ISO 14443-B, ST25TB or SRx, FeliCa, iCLASS or PicoPass, and ISO 15693. Cards this app can't read are named.
  - Watch for 125 kHz EM410x, HID Prox, AWID or IO Prox tags.
  - Read a tag's model, memory size, lock and password state, and whether NXP's factory signature matches its UID.
  - Read NFC Type 2 and ISO 15693 memory, or the MIFARE Classic sectors that a key you enter opens. It does not recover unknown keys.
  - Write a link, text, phone, email, map or Wi-Fi tag to an NTAG213, 215 or 216, and read the result back. iPhones ignore Wi-Fi tags.
  - Lock an NTAG213, 215 or 216 for good. Nobody can undo this.
  - Copy an EM410x or HID Prox fob to a T5577 blank, then read the blank back. It refuses while the original still answers.
  - Write a saved copy back to its tag, or its content to a tag of another size.
  Every write saves the tag's memory to `~/Library/Application Support/PM5 Desktop/Backups` first.
- **Batch Write** takes a CSV or TSV file and writes each row to its own tag. It checks that every row fits, saves each tag's memory, reads each result back and never writes a tag twice. Results can be exported.
- **Library** keeps tag reads and found IDs, and lists the automatic backups beside them. A saved copy can be written back to a tag.
- **Compare** compares two JSON files saved by the iPhone app or the Tags page. It shows links and text first, then the changed pages or sectors. Sectors that a key could not open are listed as not compared.
- **Antenna** measures the 125 kHz sweep and live readings on both bands, and compares them with a baseline you keep.
- **Traffic** records traffic between a reader and a card until you stop, then shows each frame with time, direction and meaning.
- **Emulate** loads a saved NFC Type 2 tag into the PM5, with a new random UID and no passwords or signature, after checking it was loaded correctly.
- **Firmware** shows what is prepared and builds what is missing. Install the [build tools](../PM5-Updates/README.md#first-time-setup-on-macos) first; **Check Tools** lists any that are missing. The first download is about 120 MB. **Send to your iPhone** checks the exported files, names them by version, and shares them with AirDrop or shows them in Finder. **Copy OS SHA-256** gives you the value to paste in the iPhone app. With **Check GitHub once a day** on, it also reports newer reviewed firmware and newer official releases.
- **Console** runs five read-only commands of the official Proxmark client built in your firmware folder, and hides tag identifiers. It offers no typed commands, so it can't reach the client's key recovery or flash commands.

## Before you connect

Use one program at a time with a PM5. Disconnect the iPhone app, and close the Proxmark client and terminal updaters. While the Tags page is connected, the app holds the USB port, so other programs on the Mac can't open it. It can't tell whether the iPhone app is still connected.

If an update fails, keep the PM5 plugged in and use **Check for Update** again before retrying. See the [updater guide](../PM5-Updates/README.md) for bootrom updates and recovery.
