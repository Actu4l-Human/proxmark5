# Local PM5 client

Run the PM desktop client from this folder. The launcher reuses the official
client at `../PM5-Updates/sources/pm5/client/proxmark3` and its bundled resources,
scripts and dictionaries. It starts the client with this folder as its working
directory. It does not require a prepared firmware-update manifest.

## Run

From the repository root:

```sh
cd PM5-Client
./pm5
```

On macOS and Linux, the launcher auto-detects a single Proxmark USB serial port.
It stops if there are zero or multiple matches. Close other clients and the
Companion connection before opening a session.

```sh
./pm5 --ports
./pm5 --port /dev/cu.usbmodem2101
./pm5 -c 'hw version; hw status'
./pm5 -c 'hw version' -i
./pm5 --offline
./pm5 --offline --incognito -c 'help'
```

Use the actual device port for `--port`; it can change after reconnecting.
On Linux, `./pm5 --ports` checks USB IDs in sysfs for `ttyACM*` interfaces;
for example, `./pm5 --port /dev/ttyACM0` selects that port explicitly.
Other systems require an explicit USB port. Offline mode omits the port entirely
and never calls port detection. Type `quit` in the interactive client to exit.

Normal client preferences, logs, history and default save paths use the native
client's `~/.proxmark3` configuration. This folder is the session working
directory; existing preferences can direct saved files elsewhere. Use
`--incognito` to disable preferences/history/logs for a session. Paths supplied
to client commands are interpreted relative to this folder unless absolute.

## Build or refresh the desktop client

The shared checkout must exist. If needed, fetch it first:

```sh
../PM5-Updates/update.py fetch
./pm5 --build
```

`--build` runs `make ... client` with the PM5/BWM platform settings. It builds
only the host desktop client and does not flash firmware. Install the host build
prerequisites from the [updater README](../PM5-Updates/README.md) if needed; a
client-only build does not require the ARM firmware compiler. Keep client and
device firmware compatible; the native client reports firmware mismatches.

The updater's `build-pm5` also rebuilds this same binary. After using
`./pm5 --build`, prepare firmware again with `../PM5-Updates/update.py build-pm5`
if the updater reports that its recorded client checksum has changed.

## Tests

```sh
python3 -m unittest discover -s tests -v
```
