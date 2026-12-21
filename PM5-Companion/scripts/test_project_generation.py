"""Integration checks for deterministic generation and local signing preservation."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

class GenerationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        shutil.copy(ROOT / 'generate_xcode_project.py', self.root)
        shutil.copy(ROOT / 'version.json', self.root)
        sources = self.root / 'Proxmark5/Sources/Core'
        sources.mkdir(parents=True)
        (sources / 'App.swift').write_text('import Foundation\n')
        self.project = self.root / 'Proxmark5.xcodeproj/project.pbxproj'
        self.run_generator()

    def run_generator(self, *args, success=True):
        result = subprocess.run([sys.executable, str(self.root / 'generate_xcode_project.py'), *args], capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def read(self):
        result = subprocess.run(['plutil', '-convert', 'json', '-o', '-', str(self.project)], check=True, capture_output=True)
        return json.loads(result.stdout)

    def configs(self, data):
        objects = data['objects']
        target = next(o for o in objects.values() if o.get('isa') == 'PBXNativeTarget' and o.get('name') == 'Proxmark5')
        return {objects[c]['name']: objects[c]['buildSettings'] for c in objects[target['buildConfigurationList']]['buildConfigurations']}

    def write(self, data):
        self.project.write_text(json.dumps(data, indent=4))

    def test_ui_test_sources_are_executable_and_drift_is_detected(self):
        tests = self.root / 'Tests/PM5UITests'
        tests.mkdir(parents=True)
        (tests / 'RecoveryTests.swift').write_text('import XCTest\n')
        self.run_generator()
        objects = self.read()['objects']
        target = next((o for o in objects.values() if o.get('name') == 'PM5UITests' and o.get('isa') == 'PBXNativeTarget'), None)
        self.assertIsNotNone(target, 'Generator must create executable UI test target')
        self.assertEqual(target['productType'], 'com.apple.product-type.bundle.ui-testing')
        self.assertTrue(target['dependencies'])
        (tests / 'Other.swift').write_text('import XCTest\n')
        self.run_generator('--check', success=False)
        self.run_generator()
        self.run_generator('--check')

    def test_swift_extension_filename_survives_openstep_parsing(self):
        filename = 'ViewModel+Live Tuning.swift'
        (self.root / 'Proxmark5/Sources/Core' / filename).write_text('import Foundation\n')
        self.run_generator()
        self.run_generator('--check')
        objects = self.read()['objects']
        target = next(o for o in objects.values() if o.get('isa') == 'PBXNativeTarget' and o.get('name') == 'Proxmark5')
        phase = next(objects[p] for p in target['buildPhases'] if objects[p]['isa'] == 'PBXSourcesBuildPhase')
        self.assertIn(filename, [objects[objects[f]['fileRef']]['path'] for f in phase['files']])

    def test_target_carries_marketing_version_and_no_bitcode(self):
        version = json.loads((ROOT / 'version.json').read_text())
        self.run_generator()
        for settings in self.configs(self.read()).values():
            self.assertEqual(settings.get('MARKETING_VERSION'), version['marketing'])
            self.assertEqual(settings.get('CURRENT_PROJECT_VERSION'), version['build'])
            self.assertNotIn('ENABLE_BITCODE', settings)

    def test_resources_phase_bundles_assets_and_privacy_manifest(self):
        objects = self.read()['objects']
        target = next(o for o in objects.values() if o.get('isa') == 'PBXNativeTarget' and o.get('name') == 'Proxmark5')
        phase = next(objects[p] for p in target['buildPhases'] if objects[p]['isa'] == 'PBXResourcesBuildPhase')
        self.assertEqual(sorted(objects[objects[f]['fileRef']]['path'] for f in phase['files']), ['Assets.xcassets', 'PrivacyInfo.xcprivacy'])

    def test_app_test_target_hosts_in_the_app_and_drift_is_detected(self):
        objects = self.read()['objects']
        app = next(i for i, o in objects.items() if o.get('isa') == 'PBXNativeTarget' and o.get('name') == 'Proxmark5')
        target = next(o for o in objects.values() if o.get('isa') == 'PBXNativeTarget' and o.get('name') == 'PM5AppTests')
        self.assertEqual(target['productType'], 'com.apple.product-type.bundle.unit-test')
        self.assertEqual([objects[d]['target'] for d in target['dependencies']], [app])
        for config in objects[target['buildConfigurationList']]['buildConfigurations']:
            settings = objects[config]['buildSettings']
            self.assertTrue(settings['TEST_HOST'].endswith('/Proxmark5.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Proxmark5'))
            self.assertEqual(settings['BUNDLE_LOADER'], '$(TEST_HOST)')
        tests = self.root / 'Tests/PM5AppTests'
        tests.mkdir(parents=True)
        (tests / 'ViewModelTests.swift').write_text('import XCTest\n')
        self.run_generator('--check', success=False)
        self.run_generator()
        self.run_generator('--check')
        objects = self.read()['objects']
        phase = next(objects[p] for p in target['buildPhases'] if objects[p]['isa'] == 'PBXSourcesBuildPhase')
        self.assertEqual([objects[objects[f]['fileRef']]['path'] for f in phase['files']], ['ViewModelTests.swift'])

    def test_missing_or_invalid_version_refuses_without_writing(self):
        before = self.project.read_bytes()
        path = self.root / 'version.json'
        for content in (None, '{"marketing": "0.5", "build": "5"}', '{"marketing": "0.5.0", "build": "five"}', '{ broken'):
            with self.subTest(content=content):
                if content is None:
                    path.unlink()
                else:
                    path.write_text(content)
                result = self.run_generator(success=False)
                self.assertIn('version.json is missing or invalid; no files changed.', result.stderr)
                self.assertEqual(before, self.project.read_bytes())

    def test_preserves_ui_target_signing(self):
        data = self.read()
        objects = data['objects']
        target = next(o for o in objects.values() if o.get('name') == 'PM5UITests' and o.get('isa') == 'PBXNativeTarget')
        for identifier in objects[target['buildConfigurationList']]['buildConfigurations']:
            objects[identifier]['buildSettings']['DEVELOPMENT_TEAM'] = 'UITESTTEAM'
        self.write(data)
        self.run_generator()
        objects = self.read()['objects']
        for identifier in objects[target['buildConfigurationList']]['buildConfigurations']:
            self.assertEqual(objects[identifier]['buildSettings'].get('DEVELOPMENT_TEAM'), 'UITESTTEAM')

    def test_preserves_independent_signing_and_conditional_values(self):
        data = self.read()
        expected = {}
        for name, settings in self.configs(data).items():
            values = {'DEVELOPMENT_TEAM': name + 'TEAM', 'PRODUCT_BUNDLE_IDENTIFIER': 'org.example.' + name,
                      'CODE_SIGN_STYLE': 'Manual', 'PROVISIONING_PROFILE_SPECIFIER': name + ' Profile',
                      'PROVISIONING_PROFILE': name + '-uuid', 'CODE_SIGN_IDENTITY[sdk=iphoneos*]': 'Apple Development: A "Quoted" Name',
                      'CODE_SIGNING_ALLOWED[sdk=iphonesimulator*]': 'NO'}
            settings.update(values)
            expected[name] = values
        self.write(data)
        self.run_generator()
        for name, settings in self.configs(self.read()).items():
            for key, value in expected[name].items():
                self.assertEqual(settings[key], value)
            self.assertEqual(settings['ASSETCATALOG_COMPILER_APPICON_NAME'], 'AppIcon')
            self.assertEqual(settings['CODE_SIGN_ENTITLEMENTS'], 'Proxmark5/Proxmark5.entitlements')
        before = self.project.read_bytes()
        self.run_generator('--check')
        self.assertEqual(before, self.project.read_bytes())

    def test_semantic_check_accepts_formatting_without_writing(self):
        self.write(self.read())
        before = self.project.read_bytes()
        self.run_generator('--check')
        self.assertEqual(before, self.project.read_bytes())

    def test_source_drift_fails_read_only_check(self):
        before = self.project.read_bytes()
        (self.root / 'Proxmark5/Sources/Core/New.swift').write_text('struct New {}')
        self.run_generator('--check', success=False)
        self.assertEqual(before, self.project.read_bytes())
        self.run_generator()
        self.run_generator('--check')

    def test_project_level_signing_inheritance_survives(self):
        data = self.read()
        for settings in self.configs(data).values():
            for key in ('DEVELOPMENT_TEAM', 'PRODUCT_BUNDLE_IDENTIFIER', 'CODE_SIGN_STYLE', 'CODE_SIGN_ENTITLEMENTS'):
                settings.pop(key)
        objects = data['objects']
        project = objects[data['rootObject']]
        for identifier in objects[project['buildConfigurationList']]['buildConfigurations']:
            config = objects[identifier]
            config['buildSettings'].update({'DEVELOPMENT_TEAM': config['name'] + 'TEAM',
                'PRODUCT_BUNDLE_IDENTIFIER': 'org.inherited.' + config['name'],
                'CODE_SIGN_STYLE': 'Manual', 'CODE_SIGN_ENTITLEMENTS': 'Custom.entitlements',
                'CODE_SIGN_IDENTITY[sdk=iphoneos*]': 'Apple Distribution'})
        self.write(data)
        self.run_generator()
        regenerated = self.read()
        for settings in self.configs(regenerated).values():
            self.assertNotIn('DEVELOPMENT_TEAM', settings)
            self.assertNotIn('PRODUCT_BUNDLE_IDENTIFIER', settings)
            self.assertNotIn('CODE_SIGN_ENTITLEMENTS', settings)
        objects = regenerated['objects']
        project = objects[regenerated['rootObject']]
        for identifier in objects[project['buildConfigurationList']]['buildConfigurations']:
            config = objects[identifier]
            self.assertEqual(config['buildSettings']['DEVELOPMENT_TEAM'], config['name'] + 'TEAM')
            self.assertEqual(config['buildSettings']['CODE_SIGN_ENTITLEMENTS'], 'Custom.entitlements')
        self.run_generator('--check')

    def test_xcconfig_reference_refuses_overwrite(self):
        for owner_type in ('PBXProject', 'PBXNativeTarget'):
            with self.subTest(owner=owner_type):
                data = self.read()
                objects = data['objects']
                owner = next(o for o in objects.values() if o.get('isa') == owner_type and (owner_type == 'PBXProject' or o.get('name') == 'Proxmark5'))
                identifier = objects[owner['buildConfigurationList']]['buildConfigurations'][0]
                objects[identifier]['baseConfigurationReference'] = 'CUSTOM_CONFIG_REFERENCE'
                self.write(data)
                before = self.project.read_bytes()
                self.run_generator(success=False)
                self.assertEqual(before, self.project.read_bytes())
                del objects[identifier]['baseConfigurationReference']
                self.write(data)

    def test_deleted_source_fails_check(self):
        (self.root / 'Proxmark5/Sources/Core/Other.swift').write_text('struct Other {}')
        self.run_generator()
        before = self.project.read_bytes()
        (self.root / 'Proxmark5/Sources/Core/App.swift').unlink()
        self.run_generator('--check', success=False)
        self.assertEqual(before, self.project.read_bytes())

    def test_first_generation_has_signing_and_resource_defaults(self):
        for settings in self.configs(self.read()).values():
            self.assertEqual(settings['DEVELOPMENT_TEAM'], '')
            self.assertEqual(settings['PRODUCT_BUNDLE_IDENTIFIER'], 'com.example.PM5Companion')
            self.assertEqual(settings['CODE_SIGN_STYLE'], 'Automatic')
            self.assertEqual(settings['CODE_SIGN_ENTITLEMENTS'], 'Proxmark5/Proxmark5.entitlements')
            self.assertEqual(settings['ASSETCATALOG_COMPILER_APPICON_NAME'], 'AppIcon')

    def test_invalid_configuration_layout_is_not_overwritten(self):
        data = self.read()
        # Remove all configuration lists, so target signing cannot be recovered.
        data['objects'] = {key: value for key, value in data['objects'].items()
                           if value.get('isa') != 'XCConfigurationList'}
        self.write(data)
        before = self.project.read_bytes()
        self.run_generator(success=False)
        self.assertEqual(before, self.project.read_bytes())

    def test_malformed_project_is_not_overwritten(self):
        self.project.write_text('{ broken')
        self.run_generator(success=False)
        self.assertEqual(self.project.read_text(), '{ broken')

if __name__ == '__main__':
    unittest.main()
