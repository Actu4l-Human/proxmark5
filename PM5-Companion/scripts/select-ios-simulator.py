#!/usr/bin/env python3
"""Print an available iPhone simulator UDID, honoring SIMULATOR_UDID."""
import json
import os
import subprocess
import sys

data = json.loads(subprocess.run(['xcrun', 'simctl', 'list', 'devices', 'available', '-j'],
                                 check=True, capture_output=True, text=True).stdout)
devices = []
for runtime, items in data['devices'].items():
    if '.iOS-' not in runtime:
        continue
    version = tuple(int(part) for part in runtime.split('.iOS-', 1)[1].split('-'))
    if version < (17,):
        continue
    for device in items:
        if device.get('isAvailable') and device['name'].startswith('iPhone'):
            devices.append(device)
requested = os.environ.get('SIMULATOR_UDID')
if requested:
    devices = [device for device in devices if device['udid'] == requested]
if not devices:
    sys.exit('No available iPhone simulator matches SIMULATOR_UDID.' if requested else 'No available iPhone simulator. Install an iOS runtime in Xcode.')
devices.sort(key=lambda device: (device.get('state') != 'Booted', device['name'], device['udid']))
print(devices[0]['udid'])
