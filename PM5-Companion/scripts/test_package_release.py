"""Exercise packaging with tiny unsigned app bundles, never with Xcode or devices."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile


SCRIPTS = Path(__file__).resolve().parent


def executable(platform=2, signature=False):
    # A thin MH_EXECUTE/arm64 header and its load commands are enough for inspection.
    commands = struct.pack('<6I', 0x32, 24, platform, 17 << 16, 27 << 16, 0)
    if signature:
        commands += struct.pack('<4I', 0x1D, 16, 128, 1)
    return struct.pack('<8I', 0xFEEDFACF, 0x0100000C, 0, 2, 1 + signature, len(commands), 0, 0) + commands


@unittest.skipUnless(shutil.which('plutil') and os.uname().sysname == 'Darwin', 'requires macOS plutil')
class PackageReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='pm5 release ')
        self.addCleanup(temp.cleanup)
        self.top = Path(temp.name).resolve()
        self.root = self.top / 'PM5-Companion'
        self.scripts = self.root / 'scripts'
        self.scripts.mkdir(parents=True)
        for name in ('package-release.sh', 'package_release.py'):
            if (SCRIPTS / name).exists():
                shutil.copyfile(SCRIPTS / name, self.scripts / name)

        self.product = 'com.example.FixturePM5'
        self.project = self.root / 'Proxmark5.xcodeproj'
        scheme = self.project / 'xcshareddata/xcschemes/Proxmark5.xcscheme'
        scheme.parent.mkdir(parents=True)
        scheme.write_text('<Scheme/>')
        pbx = self.project / 'project.pbxproj'
        pbx.write_bytes(plistlib.dumps({'rootObject': 'project', 'objects': {
            'project': {'buildConfigurationList': 'project-list'},
            'project-list': {'buildConfigurations': ['project-release']},
            'project-release': {'name': 'Release', 'buildSettings': {}},
            'product': {'isa': 'PBXNativeTarget', 'name': 'Proxmark5',
                        'productType': 'com.apple.product-type.application', 'buildConfigurationList': 'product-list'},
            'product-list': {'buildConfigurations': ['product-release']},
            'product-release': {'name': 'Release', 'buildSettings': {
                'PRODUCT_BUNDLE_IDENTIFIER': 'com.example.UnusedGeneric',
                'PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*]': self.product,
            }},
        }}))
        version = self.root / 'version.json'
        version.write_text('{"marketing":"1.0.0","build":"10"}')
        self.source = self.root / 'Proxmark5/Sources/App.swift'
        self.source.parent.mkdir(parents=True)
        self.source.write_text('struct App {}')

        self.report = self.top / 'verify result'
        self.derived = self.report / 'DerivedData-device'
        self.app = self.derived / 'Build/Products/Release-iphoneos/Proxmark5.app'
        self.app.mkdir(parents=True)
        self.output = self.top / 'release artifact'
        self.info = {'CFBundleIdentifier': self.product, 'CFBundleExecutable': 'Proxmark5',
                     'CFBundleShortVersionString': '1.0.0', 'CFBundleVersion': '10',
                     'CFBundlePackageType': 'APPL', 'CFBundleSupportedPlatforms': ['iPhoneOS'],
                     'DTPlatformName': 'iphoneos', 'DTSDKName': 'iphoneos27.3', 'DTXcodeBuild': '27C47'}
        self.write_info()
        self.binary = self.app / 'Proxmark5'
        self.binary.write_bytes(executable())
        self.binary.chmod(0o755)
        (self.app / 'Assets.car').write_bytes(b'tiny assets')
        (self.app / 'PrivacyInfo.xcprivacy').write_bytes(plistlib.dumps({'NSPrivacyTracking': False}))
        self.write_command()
        (self.report / 'checks.tsv').write_text('simulator-tests\t65\ndevice-build\t0\n')
        self.source_hashes = {str(path.relative_to(self.top)): hashlib.sha256(path.read_bytes()).hexdigest()
                              for path in (scheme, pbx, version, self.source)}
        (self.report / 'report.json').write_text(json.dumps({'source_sha256': self.source_hashes,
            'simulator_udid': 'fixture-device-identifier-not-for-release'}))

    def write_info(self):
        (self.app / 'Info.plist').write_bytes(plistlib.dumps(self.info, fmt=plistlib.FMT_BINARY))

    def write_command(self, scheme='Proxmark5', configuration='Release', sdk='iphoneos'):
        command = ['xcodebuild', '-project', 'Proxmark5.xcodeproj', '-scheme', scheme,
                   '-configuration', configuration, '-sdk', sdk, '-destination', 'generic/platform=iOS',
                   '-derivedDataPath', str(self.derived), '-resultBundlePath', str(self.report / 'device-build.xcresult'),
                   'CODE_SIGNING_ALLOWED=NO', 'CODE_SIGNING_REQUIRED=NO', 'build']
        (self.report / 'device-build.command.txt').write_text(shlex.join(command))

    def package(self, output=None, report=None):
        return subprocess.run(['bash', str(self.scripts / 'package-release.sh'),
                               '--verification-dir', str(report or self.report),
                               '--output', str(output or self.output)], capture_output=True, text=True, timeout=10)

    def assert_rejected(self, message):
        result = self.package()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.output.exists())

    def test_consistent_unsigned_release_is_reproducible_without_copying_test_evidence(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        name = 'PM5-Companion-1.0.0-10-unsigned.app.zip'
        artifact = self.output / name
        manifest_file = self.output / 'manifest.json'
        manifest_bytes = manifest_file.read_bytes()
        manifest = json.loads(manifest_bytes)
        self.assertEqual(manifest['artifact']['sha256'], hashlib.sha256(artifact.read_bytes()).hexdigest())
        self.assertFalse(manifest['verification']['tests_attested'])
        self.assertFalse(manifest['verification']['physical_hardware_verified'])
        self.assertNotIn(b'fixture-device-identifier', manifest_bytes)
        self.assertNotIn(str(self.top).encode(), manifest_bytes)
        checks = (self.output / 'SHA256SUMS').read_text().splitlines()
        self.assertIn(f'{hashlib.sha256(manifest_bytes).hexdigest()}  manifest.json', checks)
        self.assertIn(f'{hashlib.sha256(artifact.read_bytes()).hexdigest()}  {name}', checks)
        with zipfile.ZipFile(artifact) as archive:
            self.assertEqual(archive.read('Proxmark5.app/Proxmark5'), executable())
            self.assertEqual(archive.read('Proxmark5.app/Assets.car'), b'tiny assets')
            self.assertEqual(archive.getinfo('Proxmark5.app/Proxmark5').external_attr >> 16 & 0o777, 0o755)
        other = self.top / 'repeat output'
        os.utime(self.binary, (1700000000, 1700000000))
        result = self.package(output=other)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((other / name).read_bytes(), artifact.read_bytes())
        self.assertEqual((other / 'manifest.json').read_bytes(), manifest_bytes)

    def test_version_build_and_bundle_identity_must_match_checkout(self):
        for key, value in (('CFBundleShortVersionString', '0.9.0'), ('CFBundleVersion', '9'),
                           ('CFBundleIdentifier', 'com.example.WrongTarget')):
            with self.subTest(key=key):
                original = self.info[key]
                self.info[key] = value
                self.write_info()
                self.assert_rejected(key)
                self.info[key] = original

    def test_platform_must_match_plist_and_binary(self):
        self.info['CFBundleSupportedPlatforms'] = ['iPhoneSimulator']
        self.write_info()
        self.assert_rejected('CFBundleSupportedPlatforms')
        self.info['CFBundleSupportedPlatforms'] = ['iPhoneOS']
        self.write_info()
        self.binary.write_bytes(executable(platform=7))
        self.assert_rejected('Mach-O')

    def test_signed_or_provisioned_bundle_is_refused(self):
        self.binary.write_bytes(executable(signature=True))
        self.assert_rejected('code signature')
        self.binary.write_bytes(executable())
        (self.app / 'embedded.mobileprovision').write_bytes(b'not for release')
        self.assert_rejected('signing or provisioning')

    def test_missing_privacy_manifest_is_refused(self):
        (self.app / 'PrivacyInfo.xcprivacy').unlink()
        self.assert_rejected('PrivacyInfo.xcprivacy')

    def test_wrong_scheme_configuration_and_failed_device_build_are_refused(self):
        self.write_command(scheme='SomethingElse')
        self.assert_rejected('device-build command')
        self.write_command(configuration='Debug')
        self.assert_rejected('device-build command')
        self.write_command()
        (self.report / 'checks.tsv').write_text('device-build\t65\n')
        self.assert_rejected('device-build did not pass')

    def test_modified_or_new_source_requires_new_build(self):
        self.source.write_text('struct DifferentApp {}')
        self.assert_rejected('current app inputs')
        self.source.write_text('struct App {}')
        (self.source.parent / 'New.swift').write_text('struct New {}')
        self.assert_rejected('current app inputs')

    def test_existing_output_and_dangling_destination_are_not_overwritten(self):
        self.output.mkdir()
        sentinel = self.output / 'keep'
        sentinel.write_text('do not replace')
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(sentinel.read_text(), 'do not replace')
        elsewhere = self.top / 'never-create-this'
        dangling = self.top / 'dangling'
        dangling.symlink_to(elsewhere)
        result = self.package(output=dangling)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(dangling.is_symlink())
        self.assertFalse(elsewhere.exists())

    def test_symlinked_output_parent_report_and_bundle_file_are_refused(self):
        outside = self.top / 'outside'
        outside.mkdir()
        alias = self.top / 'alias'
        alias.symlink_to(outside, target_is_directory=True)
        result = self.package(output=alias / 'new')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(outside.iterdir()), [])
        report_alias = self.top / 'report alias'
        report_alias.symlink_to(self.report, target_is_directory=True)
        result = self.package(report=report_alias)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.output.exists())
        secret = outside / 'should not copy'
        secret.write_bytes(b'external file')
        (self.app / 'alias').symlink_to(secret)
        self.assert_rejected('symlink')
        self.assertEqual(secret.read_bytes(), b'external file')


if __name__ == '__main__':
    unittest.main()
