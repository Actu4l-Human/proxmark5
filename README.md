# Proxmark5

- [PM5-Companion](PM5-Companion/README.md): the iPhone app. Open [Proxmark5.xcodeproj](PM5-Companion/Proxmark5.xcodeproj) in Xcode.
- [PM5-Updates](PM5-Updates/README.md): prepare official PM5 and BWM firmware locally. Preparation does not flash a device.
- [PM5-Client](PM5-Client/README.md): launch the desktop client built by the updater from the same PM5 checkout as the firmware.
- [PM5-Desktop](PM5-Desktop/README.md): native Mac app to check and update a PM5 over USB, find, read and write tags, prepare firmware for the iPhone, and compare tag memory. Disconnect Companion and close other clients before using a PM5 over USB.

## Prepare firmware and the matching desktop client

From the repository root:

```sh
./PM5-Updates/update.py doctor
./PM5-Updates/update.py fetch --reviewed
./PM5-Updates/update.py drift
./PM5-Updates/update.py build-pm5
./PM5-Updates/update.py bundled-bwm
./PM5-Updates/update.py status
./PM5-Client/pm5 --offline --incognito -c 'help'
```

`fetch --reviewed` targets the commits in [the upstream manifest](PM5-Updates/upstream.json), while plain `fetch` advances to the official development `master` branches. `drift` reports changes to audited files. `build-pm5` builds the firmware and its matching client, and the bundled BWM image needs no GitHub CLI login. These commands do not flash hardware; the offline help command does not open a port. For prerequisites, alternate BWM sources, and explicit USB installation with `apply` or individual flash commands, see the [updater guide](PM5-Updates/README.md).

## Verify locally

Run from the repository root:

```sh
bash PM5-Companion/scripts/verify-on-mac.sh
swift test --package-path PM5-Desktop
python3 -m unittest discover -s PM5-Updates/tests -v
python3 -m unittest discover -s PM5-Client/tests -v
```

The iOS verifier requires full Xcode and an iOS 17+ iPhone simulator. Repository Actions are in [.github/workflows](.github/workflows).
