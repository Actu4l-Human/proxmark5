#!/usr/bin/env python3
"""Check source membership and resource structure without claiming an iOS build."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]

def require(condition, message):
    if not condition:
        sys.exit(message)

subprocess.run([sys.executable, str(root / 'generate_xcode_project.py'), '--check'], check=True)
pbx = json.loads(subprocess.run(['plutil', '-convert', 'json', '-o', '-', str(root / 'Proxmark5.xcodeproj/project.pbxproj')], check=True, capture_output=True, text=True).stdout)
scheme = ET.parse(root / 'Proxmark5.xcodeproj/xcshareddata/xcschemes/Proxmark5.xcscheme')
refs = scheme.findall('.//BuildableReference')
require(refs, 'Scheme has no buildable reference')
for ref in refs:
    target = ref.attrib['BlueprintIdentifier']
    require(pbx['objects'].get(target, {}).get('isa') == 'PBXNativeTarget', 'Scheme target is missing')
    require(ref.attrib['ReferencedContainer'] == 'container:Proxmark5.xcodeproj', 'Scheme references the wrong project')
test_refs = scheme.findall('.//TestableReference/BuildableReference')
require(any(pbx['objects'][ref.attrib['BlueprintIdentifier']].get('productType') == 'com.apple.product-type.bundle.ui-testing' for ref in test_refs), 'Scheme has no executable UI tests')
require(any(pbx['objects'][ref.attrib['BlueprintIdentifier']].get('productType') == 'com.apple.product-type.bundle.unit-test' for ref in test_refs), 'Scheme has no app unit tests')
with (root / 'Proxmark5/Resources/Info.plist').open('rb') as stream:
    info = plistlib.load(stream)
for key in ('NSBluetoothAlwaysUsageDescription', 'NSLocalNetworkUsageDescription', 'NSLocationWhenInUseUsageDescription', 'NSFaceIDUsageDescription'):
    require(isinstance(info.get(key), str) and info[key].strip(), f'Missing privacy description: {key}')
with (root / 'Proxmark5/Resources/PrivacyInfo.xcprivacy').open('rb') as stream:
    privacy = plistlib.load(stream)
for key in ('NSPrivacyTracking', 'NSPrivacyTrackingDomains', 'NSPrivacyCollectedDataTypes', 'NSPrivacyAccessedAPITypes'):
    require(key in privacy, f'Missing privacy manifest key: {key}')
for path in (root / 'Proxmark5/Resources/Assets.xcassets').rglob('Contents.json'):
    contents = json.loads(path.read_text())
    for image in contents.get('images', []):
        if 'filename' in image:
            require((path.parent / image['filename']).is_file(), f'Missing asset: {image["filename"]}')
print('Scheme references, privacy plist and asset JSON are consistent. Apple compile/link remains a separate check.')
