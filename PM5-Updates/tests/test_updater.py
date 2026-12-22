import argparse
import contextlib
import importlib.util
import hashlib
import io
import json
import pathlib
import re
import shutil
import subprocess
import tempfile
import termios
import unittest
from types import SimpleNamespace
from unittest.mock import patch

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'update.py'
COMMIT = '85287c5ae875990bd2dc95a2dce77ab998cf63b9'
PORT = '/dev/cu.usbmodem123'
OS_LINE = 'Iceman/master/v4.23346-1152-g85287c5ae-suspect 2026-11-30 10:00:00 0c475ac55'
BOOTROM_LINE = 'Iceman/master/v4.23346-1152-g85287c5ae-suspect 2026-11-30 09:59:59 0c475ac55'
BWM_IMAGE = 'downloads/' + COMMIT + '/proxmark5_ble_wifi_module.bin'
FPGA_IMAGE = 'sources/pm5/client/resources/fpga_pm5.bin'
FPGA_CODE = '  Usercode... 0x123456AB'


class GitOnly:
    """Answer update.py's git queries and refuse every other command, such as a flash."""

    def __init__(self, commit=COMMIT, status=''):
        self.commit, self.status = commit, status

    def __call__(self, *args, cwd=None, capture=False, env=None, echo=True):
        args = [str(arg) for arg in args]
        if args == ['git', 'rev-parse', 'HEAD']:
            output = self.commit
        elif args[:2] == ['git', 'status']:
            output = self.status
        else:
            raise AssertionError(f'unexpected command: {args}')
        return output if capture else None


def bwm_image():
    header = bytearray(288)
    header[0] = 0xE9
    header[12:14] = (12).to_bytes(2, 'little')
    header[32:36] = bytes.fromhex('3254cdab')
    header[48:61] = b'V4-4-g7d75350'
    return bytes(header)


def device_status(**changes):
    """What pm5usb.query reports for a healthy PM5 with a BWM."""
    status = {
        'port': PORT, 'nonce_ping_verified': True, 'os_line': OS_LINE, 'bootrom_line': BOOTROM_LINE,
        'version_text': ' [ FPGA ]\n' + FPGA_CODE,
        'capabilities_version': 13, 'capabilities_v13': {'is_pm5': True, 'has_bwm': True},
        'battery': {'present': True, 'gauge_ok': True, 'charge_percent': 87}, 'battery_error': None,
        'bwm_version': 'V4-4-g7d75350', 'bwm_version_error': None,
    }
    status.update(changes)
    return status


def usb_returning(status):
    return SimpleNamespace(query=lambda port: status)


class SafetyTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(SCRIPT.exists(), 'Updater has not been implemented')
        spec = importlib.util.spec_from_file_location('updater', SCRIPT)
        self.updater = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.updater)

    def test_closed_stdin_at_the_flash_prompt_cancels(self):
        with patch('builtins.input', side_effect=EOFError):
            with self.assertRaisesRegex(ValueError, r'^Cancelled; no firmware written\.$'):
                self.updater.confirm_flash(False)

    def test_missing_record_field_is_explained(self):
        message = self.updater.describe_error(KeyError('sha256'))
        self.assertIn('sha256', message)
        self.assertIn('status', message)

    def prepared_root(self, directory):
        """Point DATA at a folder holding fake checkouts, images and matching records."""
        self.updater.DATA = data = pathlib.Path(directory)
        files = {'sources/pm5/armsrc/obj/fullimage.elf': b'fullimage',
                 'sources/pm5/bootrom/obj/bootrom.elf': b'bootrom',
                 'sources/pm5/client/proxmark3': b'client',
                 'sources/pm5/client/src/cmdbwm.c': b'"pm5 bwm upgrade"',
                 'sources/pm5/client/src/proxmark3.c': b'--no-bwm',
                 FPGA_IMAGE: bytes.fromhex('0a000000 12345678 0a000000 123456ab 0a000000 12'),
                 BWM_IMAGE: bwm_image()}
        for name, content in files.items():
            path = data / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        (data / BWM_IMAGE).with_suffix('.sha512.txt').write_text(hashlib.sha512(bwm_image()).hexdigest())
        (data / FPGA_IMAGE).with_suffix('.sha512.txt').write_text(hashlib.sha512((data / FPGA_IMAGE).read_bytes()).hexdigest())
        for target in ('pm5', 'bwm'):
            (data / 'sources' / target / '.git').mkdir(parents=True)
        with patch.object(self.updater, 'run', GitOnly()):
            self.updater.record('pm5', data / 'sources/pm5/armsrc/obj/fullimage.elf', bwm_enabled=True,
                                bootrom_sha256=self.updater.sha256(data / 'sources/pm5/bootrom/obj/bootrom.elf'),
                                client_sha256=self.updater.sha256(data / 'sources/pm5/client/proxmark3'),
                                os_line=OS_LINE, bootrom_line=BOOTROM_LINE, os_label_canonical=True)
            self.updater.record('bwm', data / BWM_IMAGE, method='test')
        return data

    def test_wireless_export_binds_the_original_elf_and_refuses_base_only_or_changed_builds(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()), \
                patch('sys.argv', ['update.py', 'export-os']), contextlib.redirect_stdout(io.StringIO()) as out:
            data = self.prepared_root(directory)
            record = data / 'state/pm5.json'
            prepared = json.loads(record.read_text())
            output = data / 'state/wireless/fullimage.elf'
            raw = data / prepared['image']
            for flag in (False, None, 'false'):
                record.write_text(json.dumps({**prepared, 'bwm_enabled': flag}))
                with self.assertRaisesRegex(ValueError, 'BWM-enabled'):
                    self.updater.main()
                self.assertFalse(output.exists())
            record.write_text(json.dumps(prepared))
            raw.write_bytes(b'changed')
            with self.assertRaisesRegex(ValueError, 'changed since preparation'):
                self.updater.main()
            self.assertFalse(output.exists())
            raw.write_bytes(b'fullimage')
            self.updater.main()
            self.assertEqual(b'fullimage', raw.read_bytes())
            digest = hashlib.sha256(b'fullimage').digest()
            self.assertEqual(b'fullimagePM5-BWM-OS-v1\0' + digest, output.read_bytes())
            self.assertIn(digest.hex(), out.getvalue())
            self.assertIn(str(output), out.getvalue())

    def test_rejects_wrong_chip_and_merged_images(self):
        with tempfile.TemporaryDirectory() as directory:
            image = pathlib.Path(directory) / 'image.bin'
            for magic, chip in ((0, 12), (233, 5)):
                header = bytearray(288)
                header[0] = magic
                header[12:14] = chip.to_bytes(2, 'little')
                image.write_bytes(header)
                with self.assertRaises(ValueError):
                    self.updater.validate_bwm(image)

    def test_requires_application_descriptor(self):
        with tempfile.TemporaryDirectory() as directory:
            image = pathlib.Path(directory) / 'image.bin'
            header = bytearray(288)
            header[0] = 233
            header[12:14] = (12).to_bytes(2, 'little')
            image.write_bytes(header)
            with self.assertRaises(ValueError):
                self.updater.validate_bwm(image)
            header[32:36] = bytes.fromhex('3254cdab')
            image.write_bytes(header)
            self.updater.validate_bwm(image)

    def test_stale_or_modified_build_cannot_be_flashed(self):
        with tempfile.TemporaryDirectory() as directory:
            image = pathlib.Path(directory) / 'fullimage.elf'
            image.write_bytes(b'original')
            record = {'commit': 'abc', 'sha256': self.updater.sha256(image)}
            self.updater.validate_record(image, record, 'abc')
            with self.assertRaises(ValueError):
                self.updater.validate_record(image, record, 'def')
            image.write_bytes(b'changed')
            with self.assertRaises(ValueError):
                self.updater.validate_record(image, record, 'abc')

    def test_network_connections_are_rejected_for_flashing(self):
        for port in ('tcp:192.168.1.2:18888', 'bt:Proxmark5', '/dev/cu.Bluetooth-Incoming-Port'):
            with self.assertRaises(argparse.ArgumentTypeError):
                self.updater.usb_port(port)
        self.assertEqual('/dev/cu.usbmodem123', self.updater.usb_port('/dev/cu.usbmodem123'))

    def test_dirty_source_is_preserved_and_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            self.updater.DATA = pathlib.Path(directory)
            checkout = pathlib.Path(directory) / 'sources' / 'pm5'
            checkout.mkdir(parents=True)
            subprocess.run(['git', 'init', '--quiet', str(checkout)], check=True)
            changed = checkout / 'local-work.txt'
            changed.write_text('keep this')
            with self.assertRaises(ValueError):
                self.updater.clean('pm5')
            self.assertEqual('keep this', changed.read_text())

    def test_missing_sources_name_the_fetch_command(self):
        with tempfile.TemporaryDirectory() as directory:
            self.updater.DATA = pathlib.Path(directory)
            with self.assertRaisesRegex(ValueError, '^pm5 sources are missing. Run ./update.py fetch first.$'):
                self.updater.clean('pm5')
            with patch('sys.argv', ['update.py', 'build-pm5']), \
                    self.assertRaisesRegex(ValueError, '^pm5 sources are missing. Run ./update.py fetch first.$'):
                self.updater.main()

    def test_macos_detection_filters_unrelated_devices_and_deduplicates(self):
        tree = [
            {'idVendor': 0x9AC4, 'idProduct': 0x4B8F,
             'IORegistryEntryChildren': [
                 {'IOCalloutDevice': '/dev/cu.usbmodem123'},
                 {'IOCalloutDevice': '/dev/cu.usbmodem123'}]},
            {'idVendor': 0x1234, 'idProduct': 0x5678,
             'IORegistryEntryChildren': [{'IOCalloutDevice': '/dev/cu.usbmodem456'}]},
        ]
        self.assertEqual(['/dev/cu.usbmodem123'], self.updater.macos_ports(tree))

    def test_macos_detection_recognizes_alternate_proxmark_id_and_tty_fallback(self):
        tree = [{'idVendor': 0x2D2D, 'idProduct': 0x504D,
                 'IORegistryEntryChildren': [{'IODialinDevice': '/dev/tty.usbmodem321'}]}]
        self.assertEqual(['/dev/tty.usbmodem321'], self.updater.macos_ports(tree))

    def test_linux_detection_matches_proxmark_ids_and_skips_others(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            sysfs = root / 'class' / 'tty'

            def device(index, vendor, product):
                usb = root / 'devices' / 'usb1' / f'1-{index}'
                interface = usb / f'1-{index}:1.0'
                interface.mkdir(parents=True)
                (usb / 'idVendor').write_text(vendor + '\n')
                if product is not None:
                    (usb / 'idProduct').write_text(product + '\n')
                tty = sysfs / f'ttyACM{index}'
                tty.mkdir(parents=True)
                (tty / 'device').symlink_to(interface, target_is_directory=True)

            device(0, '9ac4', '4b8f')
            device(1, '1234', '5678')
            device(2, '9ac4', None)
            device(3, 'bad-id', '504D')
            self.assertEqual(['/dev/ttyACM0'], self.updater.linux_ports(sysfs))
            device(4, '2D2D', '504D')
            self.assertEqual(['/dev/ttyACM0', '/dev/ttyACM4'], self.updater.linux_ports(sysfs))

    def test_detect_ports_dispatches_by_platform(self):
        with patch('sys.platform', 'linux'), patch.object(self.updater, 'linux_ports', return_value=['/dev/ttyACM1']), \
                patch.object(self.updater.subprocess, 'run', side_effect=AssertionError('unexpected IORegistry probe')):
            self.assertEqual(['/dev/ttyACM1'], self.updater.detect_ports())
            self.assertEqual('/dev/ttyACM0', self.updater.resolve_port('/dev/ttyACM0'))
        with patch('sys.platform', 'win32'):
            with self.assertRaisesRegex(ValueError, r'^Automatic USB detection supports macOS and Linux\. Specify --port explicitly\.$'):
                self.updater.detect_ports()
        with self.assertRaisesRegex(argparse.ArgumentTypeError, '/dev/ttyACM0'):
            self.updater.usb_port('not-a-serial-port')

    def test_auto_selects_one_port(self):
        with patch.object(self.updater, 'detect_ports', return_value=['/dev/cu.usbmodem123']):
            self.assertEqual('/dev/cu.usbmodem123', self.updater.resolve_port(None))
            self.assertEqual('/dev/cu.usbmodem123', self.updater.resolve_port('auto'))

    def test_auto_refuses_zero_or_multiple_ports(self):
        for ports in ([], ['/dev/cu.usbmodem123', '/dev/cu.usbmodem456']):
            with patch.object(self.updater, 'detect_ports', return_value=ports):
                with self.assertRaisesRegex(ValueError, '--port'):
                    self.updater.resolve_port(None)

    def test_explicit_port_bypasses_detection(self):
        with patch.object(self.updater, 'detect_ports', side_effect=AssertionError('should not enumerate')):
            self.assertEqual('/dev/cu.usbmodem999', self.updater.resolve_port('/dev/cu.usbmodem999'))

    def test_missing_port_stops_before_preparing_or_flashing(self):
        with patch.object(self.updater, 'detect_ports', return_value=[]), \
                patch.object(self.updater, 'client', side_effect=AssertionError('must not run client')), \
                patch('sys.argv', ['update.py', 'flash-pm5', '--yes']):
            with self.assertRaisesRegex(ValueError, 'No Proxmark'):
                self.updater.main()

    def test_status_reports_unfetched_targets_without_raising(self):
        with tempfile.TemporaryDirectory() as directory:
            self.updater.DATA = pathlib.Path(directory)
            out = io.StringIO()
            with patch('sys.argv', ['update.py', 'status']), contextlib.redirect_stdout(out):
                self.updater.main()
            self.assertIn('pm5: not-fetched\n', out.getvalue())
            self.assertIn('bwm: not-fetched\n', out.getvalue())
            out = io.StringIO()
            with patch('sys.argv', ['update.py', 'status', '--json']), contextlib.redirect_stdout(out):
                self.updater.main()
            report = json.loads(out.getvalue())
            self.assertEqual({'pm5': 'not-fetched', 'bwm': 'not-fetched'},
                             {target: info['state'] for target, info in report.items()})

    def test_status_shows_only_matching_image_fingerprints(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()):
            data = self.prepared_root(directory)
            digest = hashlib.sha256(b'fullimage').hexdigest()
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.updater.print_status()
            self.assertIn('sha256: ' + digest, out.getvalue())
            (data / 'sources/pm5/armsrc/obj/fullimage.elf').write_bytes(b'changed')
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.updater.print_status()
            self.assertIn('pm5: image-changed', out.getvalue())
            self.assertNotIn(digest, out.getvalue())

    def test_inspect_target_names_the_first_missing_piece(self):
        with tempfile.TemporaryDirectory() as directory:
            data = self.prepared_root(directory)
            git = GitOnly()
            image = data / BWM_IMAGE
            with patch.object(self.updater, 'run', git):
                for target in ('pm5', 'bwm'):
                    self.assertEqual('ready', self.updater.inspect_target(target)['state'])
                self.assertEqual(OS_LINE, self.updater.inspect_target('pm5')['os_line'])
                self.assertEqual('V4-4-g7d75350', self.updater.inspect_target('bwm')['image_version'])
                git.status = '?? local-work.txt'
                self.assertEqual('dirty-source', self.updater.inspect_target('pm5')['state'])
                git.status = ''
                git.commit = '0bf02faa49649e51e07896e42943beaf0a38e334'
                stale = self.updater.inspect_target('pm5')
                self.assertEqual(('stale-source', COMMIT, git.commit),
                                 (stale['state'], stale['recorded_commit'], stale['source_commit']))
                git.commit = COMMIT
                image.unlink()
                self.assertEqual('image-missing', self.updater.inspect_target('bwm')['state'])
                self.assertIsNone(self.updater.inspect_target('bwm')['image_version'])
                image.write_bytes(bwm_image()[:-1] + b'\x01')
                self.assertEqual('image-changed', self.updater.inspect_target('bwm')['state'])
                (data / 'state' / 'pm5.json').unlink()
                self.assertEqual('not-prepared', self.updater.inspect_target('pm5')['state'])
                self.assertEqual(COMMIT, self.updater.inspect_target('pm5')['source_commit'])
                shutil.rmtree(data / 'sources' / 'bwm' / '.git')
                self.assertEqual('not-fetched', self.updater.inspect_target('bwm')['state'])
                self.assertIsNone(self.updater.inspect_target('bwm')['source_commit'])

    def test_records_store_paths_relative_to_the_data_root(self):
        with tempfile.TemporaryDirectory() as directory:
            data = self.prepared_root(directory)
            record = json.loads((data / 'state' / 'pm5.json').read_text())
            self.assertEqual('sources/pm5/armsrc/obj/fullimage.elf', record['image'])
            with patch.object(self.updater, 'run', GitOnly()):
                _, image = self.updater.prepared('pm5')
                self.assertEqual(data / 'sources/pm5/armsrc/obj/fullimage.elf', image)
                record.pop('os_line')
                record['image'] = str(image)  # An absolute path from an older record still resolves.
                (data / 'state' / 'pm5.json').write_text(json.dumps(record))
                with self.assertRaisesRegex(ValueError, '^Prepared PM5 record predates this updater. Run build-pm5 again.$'):
                    self.updater.prepared('pm5')
                record['os_line'] = OS_LINE
                (data / 'state' / 'pm5.json').write_text(json.dumps(record))
                self.assertEqual(image, self.updater.prepared('pm5')[1])

    def test_version_line_mirrors_the_firmware_suffixes(self):
        template = ('#include "common.h"\nconst struct version_information_t SECTVERSINFO g_version_information = {\n'
                    '    VERSION_INFORMATION_MAGIC,\n    1,\n    1,\n    %d,\n'
                    '    "Iceman/master/v4.23346-1152-g85287c5ae",\n    "2026-11-30 10:00:00",\n    "0c475ac55"\n};\n')
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / 'version_pm3.c'
            for clean, suffix in ((0, '-unclean'), (1, ''), (2, '-suspect')):
                path.write_text(template % clean)
                self.assertEqual(f'Iceman/master/v4.23346-1152-g85287c5ae{suffix} 2026-11-30 10:00:00 0c475ac55',
                                 self.updater.version_line(path))
            path.write_text('#include "common.h"\n')
            with self.assertRaises(ValueError):
                self.updater.version_line(path)

    def test_canonical_label_needs_the_tagged_nine_digit_form_of_the_commit(self):
        canonical = self.updater.os_label_canonical
        self.assertTrue(canonical('Iceman/master/v4.23346-1152-g85287c5ae-suspect', COMMIT))
        self.assertTrue(canonical('Iceman/master/v4.23346-1152-g85287c5ae', COMMIT))
        for label in ('Iceman/master/85287c5-suspect', 'Iceman/master/v4.23346-1152-g0b9597e8f-suspect',
                      'Iceman/master/v4.23346-1152-g85287c5ae-dirty-suspect',
                      'Iceman/master/v4.23346-1152-g85287c5ae-unclean'):
            with self.subTest(label=label):
                self.assertFalse(canonical(label, COMMIT))

    def test_app_reviewed_tokens_follow_the_apps_gate(self):
        tokens = self.updater.app_reviewed_tokens()
        self.assertEqual(['c1dc5df9e', '85287c5ae'], tokens)
        reviewed = 'Iceman/master/v4.23346-1152-g85287c5ae-suspect'
        self.assertTrue(self.updater.app_reviews_label(reviewed, tokens))
        self.assertTrue(self.updater.app_reviews_label('Iceman/master/v4.21611-878-gc1dc5df9e', tokens))
        self.assertFalse(self.updater.app_reviews_label('Iceman/master/v4.23346-1200-gd41d1264a-suspect', tokens))
        self.assertFalse(self.updater.app_reviews_label('Iceman/master/85287c5-suspect', tokens))
        self.assertIsNone(self.updater.app_reviews_label(reviewed, None))
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / 'upstream.json'
            self.assertIsNone(self.updater.app_reviewed_tokens(path))
            for invalid in ('not json', '{"app_reviewed_os": "x"}', '{"app_reviewed_os": [null]}'):
                path.write_text(invalid)
                self.assertIsNone(self.updater.app_reviewed_tokens(path))
            self.updater.UPSTREAM = path
            with self.assertRaisesRegex(ValueError, 'missing or malformed'):
                self.updater.fetch(reviewed=True)

    def test_audited_objects_have_hashes(self):
        manifest = json.loads(self.updater.UPSTREAM.read_text())
        for target in ('pm5', 'bwm'):
            self.assertTrue(manifest[target]['sources'])
            for item in manifest[target]['sources']:
                self.assertRegex(item['sha256'], '^[0-9a-f]{64}$')
                self.assertGreater(item['size_bytes'], 0)

    def test_status_flags_a_ready_build_the_app_will_not_update_from(self):
        with tempfile.TemporaryDirectory() as directory:
            data = self.prepared_root(directory)
            unreviewed = 'Iceman/master/v4.23346-1200-gd41d1264a-suspect 2026-11-30 21:22:58 9b318fd1e'
            with patch.object(self.updater, 'run', GitOnly()):
                self.assertTrue(self.updater.inspect_target('pm5')['app_reviewed'])
                record = json.loads((data / 'state' / 'pm5.json').read_text())
                record['os_line'] = unreviewed
                (data / 'state' / 'pm5.json').write_text(json.dumps(record))
                info = self.updater.inspect_target('pm5')
                self.assertEqual(('ready', False), (info['state'], info['app_reviewed']))
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    self.updater.print_status()
                self.assertIn(self.updater.APP_REVIEW_HINT, out.getvalue())

    def test_flash_command_shapes(self):
        executable = '/data/sources/pm5/client/proxmark3'
        image = pathlib.Path('/data/' + BWM_IMAGE)
        flash = self.updater.flash_command
        base = [executable, '--port', PORT]
        self.assertEqual(base + ['--flash', '--no-bwm', '--image', str(image)],
                         flash('flash-pm5', executable, PORT, image))
        self.assertEqual(base + ['--flash', '--no-bwm', '--no-fpga', '--image', str(image)],
                         flash('flash-pm5', executable, PORT, image, no_fpga=True))
        self.assertEqual(base + ['--flash', '--unlock-bootloader', '--no-fpga', '--no-bwm', '--image', str(image)],
                         flash('flash-bootrom', executable, PORT, image))
        self.assertEqual(base + ['-c', f'pm5 bwm upgrade -f "{image}"'], flash('flash-bwm', executable, PORT, image))
        self.assertEqual(base + ['-c', f'pm5 bwm upgrade -f "{image}" --delay 40'],
                         flash('flash-bwm', executable, PORT, image, 40))

    def test_client_command_paths_cannot_break_the_quoted_filename(self):
        for stage in ('flash-bwm', 'flash-fpga'):
            for special in ('"', "'", ';', '\n', '\r', 'x' * 1000):
                with self.subTest(stage=stage, special=special), self.assertRaises(ValueError):
                    self.updater.flash_command(stage, 'client', PORT, pathlib.Path(f'/dir/{special}firmware.bin'))

    def test_flash_refuses_old_command_tree_and_negative_delay(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()):
            data = self.prepared_root(directory)
            with patch('sys.argv', ['update.py', 'flash-bwm', '--port', PORT, '--dry-run', '--delay', '-1']), \
                    self.assertRaisesRegex(ValueError, 'cannot be negative'):
                self.updater.main()
            for name in ('cmdbwm.c', 'proxmark3.c'):
                path = data / 'sources/pm5/client/src' / name
                original = path.read_bytes()
                path.write_bytes(b'legacy')
                with patch('sys.argv', ['update.py', 'flash-pm5', '--port', PORT, '--dry-run']), \
                        self.assertRaisesRegex(ValueError, 'predates'):
                    self.updater.main()
                path.write_bytes(original)

    def test_bwm_preflight_refuses_links_that_cannot_update(self):
        good = device_status()
        unreadable = {'present': False, 'gauge_ok': True, 'charge_percent': 0}
        cases = [
            ({'capabilities_v13': None}, 'did not report PM5 capabilities v13'),
            ({'capabilities_v13': {'is_pm5': False, 'has_bwm': True}}, 'did not report PM5 capabilities v13'),
            ({'capabilities_v13': {'is_pm5': True, 'has_bwm': False}}, 'built without BWM support'),
            ({'bwm_version': None, 'bwm_version_error': 'No reply to command 017e'},
             'did not report a running version (No reply to command 017e)'),
            ({'battery': None, 'battery_error': 'x'}, 'BWM battery is 0% (or unreadable)'),
            ({'battery': unreadable}, 'BWM battery is 0% (or unreadable)'),
            ({'battery': {'present': True, 'gauge_ok': False, 'charge_percent': 90}}, '(or unreadable)'),
            ({'battery': {'present': True, 'gauge_ok': True, 'charge_percent': 49}}, 'BWM battery is 49%'),
        ]
        with tempfile.TemporaryDirectory() as directory:
            image = pathlib.Path(directory) / 'proxmark5_ble_wifi_module.bin'
            image.write_bytes(bwm_image())
            for changes, message in cases:
                with self.subTest(message=message), \
                        patch.object(self.updater, 'load_usb', return_value=usb_returning({**good, **changes})), \
                        contextlib.redirect_stdout(io.StringIO()) as out:
                    with self.assertRaisesRegex(ValueError, re.escape(message)):
                        self.updater.bwm_preflight(PORT, image, False)
                    self.assertNotIn('Running BWM', out.getvalue())
            # The override proceeds; a readable but low charge is still shown.
            for battery, text in (({'present': True, 'gauge_ok': True, 'charge_percent': 30}, 'BWM battery: 30%'),
                                  (unreadable, 'BWM battery: unreadable')):
                with self.subTest(text=text), \
                        patch.object(self.updater, 'load_usb', return_value=usb_returning({**good, 'battery': battery})), \
                        contextlib.redirect_stdout(io.StringIO()) as out:
                    self.updater.bwm_preflight(PORT, image, True)
                    self.assertIn('Running BWM: V4-4-g7d75350\nImage version: V4-4-g7d75350\n' + text, out.getvalue())

    def test_dry_run_validates_and_prints_without_running_or_prompting(self):
        with tempfile.TemporaryDirectory() as directory:
            data = self.prepared_root(directory)
            for name in ('flash-pm5', 'flash-bootrom', 'flash-bwm'):
                out = io.StringIO()
                with self.subTest(command=name), patch.object(self.updater, 'run', GitOnly()), \
                        patch.object(self.updater, 'detect_ports', return_value=[PORT]), \
                        patch.object(self.updater, 'load_usb', return_value=usb_returning(device_status())), \
                        patch('builtins.input', side_effect=AssertionError('must not prompt')), \
                        patch('sys.argv', ['update.py', name, '--dry-run']), contextlib.redirect_stdout(out):
                    # GitOnly answers the git queries and raises on the client command, so passing proves it never ran.
                    self.updater.main()
                text = out.getvalue()
                image = {'flash-pm5': 'sources/pm5/armsrc/obj/fullimage.elf',
                         'flash-bootrom': 'sources/pm5/bootrom/obj/bootrom.elf', 'flash-bwm': BWM_IMAGE}[name]
                self.assertIn(f'Apply {name} to {PORT}\nImage: {data / image}\n'
                              f'SHA-256: {self.updater.sha256(data / image)}\nDry run: would execute: ', text)
                self.assertEqual(name == 'flash-bootrom', '--unlock-bootloader' in text)
                self.assertEqual(name == 'flash-bwm', 'Running BWM: V4-4-g7d75350\n' in text)
                self.assertNotIn('Client finished', text)

    def test_verify_fails_on_an_os_mismatch_and_passes_on_a_match(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepared_root(directory)
            with patch.object(self.updater, 'run', GitOnly()):
                out = io.StringIO()
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(device_status())), \
                        contextlib.redirect_stdout(out):
                    self.updater.verify(PORT)
                text = out.getvalue()
                for line in ('PASS ping', 'PASS pm5-os', 'PASS capabilities', 'PASS bwm-version',
                             'INFO bootrom: ' + BOOTROM_LINE, 'INFO battery: 87%',
                             'A matching version report is not proof of installed image bytes.'):
                    self.assertIn(line, text)
                # The upstream bwm_ver_tag rule: the image's describe string ends with -g + the running hash.
                out = io.StringIO()
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(device_status(bwm_version='7d75350'))), \
                        contextlib.redirect_stdout(out):
                    self.updater.verify(PORT)
                self.assertIn('PASS bwm-version: running 7d75350, image V4-4-g7d75350', out.getvalue())
                out = io.StringIO()
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(device_status(bwm_version='V3-0-g1111111'))), \
                        contextlib.redirect_stdout(out):
                    self.updater.verify(PORT)
                self.assertIn('SKIP bwm-version: running V3-0-g1111111, image V4-4-g7d75350; not the prepared image',
                               out.getvalue())
                out = io.StringIO()
                stale = device_status(os_line='Iceman/master/85287c5-suspect 2026-11-28 10:00:00 0c475ac55')
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(stale)), \
                        contextlib.redirect_stdout(out), \
                        self.assertRaisesRegex(ValueError, '^Device does not match the prepared firmware.$'):
                    self.updater.verify(PORT)
                text = out.getvalue()
                self.assertIn('FAIL pm5-os: device "Iceman/master/85287c5-suspect 2026-11-28 10:00:00 0c475ac55", '
                              'prepared "' + OS_LINE + '"', text)
                self.assertNotIn('not proof of installed image bytes', text)
                out = io.StringIO()
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(device_status(capabilities_v13=None))), \
                        contextlib.redirect_stdout(out), \
                        self.assertRaisesRegex(ValueError, '^Device does not match the prepared firmware.$'):
                    self.updater.verify(PORT)
                self.assertIn('FAIL capabilities', out.getvalue())

    def test_missing_bwm_record_suggests_bundled_image_without_a_bwm_checkout(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            data = self.prepared_root(directory)
            shutil.rmtree(data / 'sources/bwm')
            (data / 'state/bwm.json').unlink()
            self.updater.print_status()
            self.assertIn('Run ./update.py bundled-bwm.', out.getvalue())
            with patch('sys.argv', ['update.py', 'flash-bwm', '--port', PORT, '--dry-run']), \
                    self.assertRaisesRegex(ValueError, 'No prepared bwm image.*bundled-bwm'):
                self.updater.main()

    def test_bundled_without_bwm_checkout_and_sidecar_validation(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()), \
                patch('sys.argv', ['update.py', 'bundled-bwm']):
            data = self.prepared_root(directory)
            shutil.rmtree(data / 'sources/bwm')
            image = data / 'sources/pm5/client/resources/proxmark5_ble_wifi_module.bin'
            with self.assertRaisesRegex(ValueError, 'bundles no BWM'):
                self.updater.main()
            image.write_bytes(bwm_image())
            with self.assertRaisesRegex(ValueError, 'Missing proxmark5_ble_wifi_module.sha512.txt'):
                self.updater.main()
            sidecar = image.with_suffix('.sha512.txt')
            for bad in ('', '0' * 128, 'xyz'):
                sidecar.write_text(bad)
                with self.assertRaisesRegex(ValueError, 'does not match'):
                    self.updater.main()
            sidecar.write_text(hashlib.sha512(bwm_image()).hexdigest().upper() + '  ' + image.name + '\n')
            self.updater.main()
            info = self.updater.inspect_target('bwm')
            self.assertEqual(('ready', 'bundled with proxmark3'), (info['state'], info['method']))
            self.assertEqual(image, self.updater.prepared('bwm')[1])
            with patch.object(self.updater, 'run', GitOnly(status=' M README.md')), contextlib.redirect_stdout(io.StringIO()) as out:
                self.updater.print_status()
                hint = out.getvalue().split('bwm: dirty-source')[1]
                self.assertIn('local changes in sources/pm5', hint)
                self.assertNotIn('sources/bwm', hint)
            sidecar.unlink()
            with patch('sys.argv', ['update.py', 'flash-bwm', '--port', PORT, '--dry-run']), \
                    self.assertRaisesRegex(ValueError, 'Missing proxmark5_ble_wifi_module.sha512.txt'):
                self.updater.main()

    def test_usb_poll_recovers_from_a_disappearing_terminal_and_honors_deadline(self):
        with patch.object(self.updater, 'detect_ports', side_effect=[[PORT], [PORT + '2'], [PORT]]), \
                patch.object(self.updater, 'load_usb') as usb, patch('time.sleep'):
            usb.return_value.query.side_effect = [termios.error(6, 'Device not configured'), device_status(),
                                                  termios.error(6, 'Device not configured')]
            self.assertEqual((PORT + '2', device_status()), self.updater.wait_for_device())
            with patch('time.monotonic', side_effect=[0, 0, 2]), self.assertRaisesRegex(ValueError, 'No PM5 answered'):
                self.updater.wait_for_device(timeout=1)

    @contextlib.contextmanager
    def installation(self, statuses, client_error=None):
        calls = []
        def run(*args, **kwargs):
            if args[0] == 'git':
                return GitOnly()(*args, **kwargs)
            calls.append(args)
            if client_error is not None and '-c' in args:
                raise subprocess.CalledProcessError(client_error, args)
        with tempfile.TemporaryDirectory(prefix='PM5 test ') as directory, patch.object(self.updater, 'run', run), \
                patch.object(self.updater, 'detect_ports', side_effect=lambda: [PORT + '2'] if calls else [PORT]), \
                patch.object(self.updater, 'load_usb') as usb, patch('time.sleep'), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            data = self.prepared_root(directory)
            usb.return_value.query.side_effect = statuses
            yield data, calls, out

    def test_apply_hands_off_to_fpga_on_verified_new_port_even_without_bwm(self):
        for code in ('  Usercode... 0xAB563412', '  Usercode... unknown'):
            statuses = [device_status(version_text=code), device_status()]
            with self.subTest(code=code), self.installation(statuses) as (data, calls, out):
                (data / 'state/bwm.json').unlink()
                self.updater.apply(PORT, True, False, False, False)
                self.assertEqual(2, len(calls))
                self.assertIn('--no-fpga', calls[0])
                self.assertIn('--no-bwm', calls[0])
                self.assertIn(PORT, calls[0])
                self.assertEqual(('--port', PORT + '2', '-c', f'pm5 fpga upgrade -f "{data / FPGA_IMAGE}"'), calls[1][1:])
                self.assertIn('0x123456AB', out.getvalue())

    def test_failed_fpga_readback_or_client_timeout_stops_before_bwm(self):
        outdated = device_status(version_text='  Usercode... 0x00000000', bwm_version='V1')
        for reply in (outdated, device_status(version_text='')):
            with self.installation([outdated, reply]) as (_, calls, _):
                with self.assertRaisesRegex(ValueError, 'FPGA usercode'):
                    self.updater.apply(PORT, True, False, False, False)
                self.assertEqual(2, len(calls))
                self.assertIn('pm5 fpga upgrade', calls[-1][-1])
        with self.installation([outdated], client_error=252) as (_, calls, _):
            with self.assertRaises(subprocess.CalledProcessError) as raised:
                self.updater.apply(PORT, True, False, False, False)
            self.assertEqual(252, raised.exception.returncode)
            self.assertIn('pm5 fpga upgrade', calls[-1][-1])

    def test_apply_checks_fpga_image_and_sidecar_before_writing_and_previews_both_stages(self):
        with self.installation([]) as (data, calls, out):
            self.updater.apply(PORT, False, True, False, False)
            self.assertIn('--flash --no-bwm --no-fpga', out.getvalue())
            self.assertIn('pm5 fpga upgrade', out.getvalue())
            image = data / FPGA_IMAGE
            image.write_bytes(bytes.fromhex('0a000000 12345678') + bytes(64))
            with self.assertRaisesRegex(ValueError, 'does not match'):
                self.updater.apply(PORT, True, False, False, False)
            image.with_suffix('.sha512.txt').write_text(hashlib.sha512(image.read_bytes()).hexdigest())
            with self.assertRaisesRegex(ValueError, 'usercode'):
                self.updater.apply(PORT, True, False, False, False)
            self.updater.apply(PORT, False, True, True, False)
            self.assertFalse(calls)

    def test_apply_skips_bwm_when_latest_preflight_matches_even_with_low_charge(self):
        for initial in (None, 'V1'):
            current = device_status(bwm_version='7d75350', battery=None)
            with self.subTest(initial=initial), self.installation([device_status(bwm_version=initial), current]) as (_, calls, out):
                self.updater.apply(PORT, True, False, False, False)
                self.assertEqual(1, len(calls))
                self.assertIn('BWM already runs 7d75350; not flashed.', out.getvalue())

    def test_apply_verifies_unconfirmed_bwm_end_without_resending_or_masking_other_failures(self):
        old = device_status(bwm_version='V1')
        with self.installation([old, old, old, device_status(bwm_version='7d75350')], client_error=252) as (_, calls, out):
            self.updater.apply(PORT, True, False, True, False)
            self.assertIn('unconfirmed', out.getvalue())
            self.assertIn('PASS bwm-version', out.getvalue())
            self.assertEqual(2, len(calls))
            self.assertIn('pm5 bwm upgrade', calls[-1][-1])
        for code in (235, 248, -4):
            with self.subTest(code=code), self.installation([old, old], client_error=code) as (_, calls, _):
                with self.assertRaises(subprocess.CalledProcessError) as raised:
                    self.updater.apply(PORT, True, False, True, False)
                self.assertEqual(code, raised.exception.returncode)
                self.assertEqual(2, len(calls))

    def test_missing_bwm_end_never_passes_without_matching_readback(self):
        old = device_status(bwm_version='V1')
        with self.installation([old, old, old], client_error=252) as (_, calls, out), \
                patch('time.monotonic', side_effect=[0, 0, 1, 1, 62]):
            with self.assertRaisesRegex(ValueError, 'BWM reports V1; expected V4'):
                self.updater.apply(PORT, True, False, True, False)
            self.assertEqual(2, len(calls))
            self.assertNotIn('PASS bwm-version', out.getvalue())
        with self.installation([old], client_error=252) as (_, calls, _), \
                patch('sys.argv', ['update.py', 'flash-bwm', '--yes', '--port', PORT]):
            with self.assertRaisesRegex(ValueError, 'unconfirmed.*verify'):
                self.updater.main()
            self.assertEqual(1, len(calls))

    def test_apply_accepts_only_the_dialin_alias_for_the_sole_detected_modem(self):
        dialin = PORT.replace('/dev/cu.', '/dev/tty.')
        with self.installation([device_status(), device_status()]) as (_, calls, _):
            with self.assertRaisesRegex(ValueError, 'apply requires'):
                self.updater.apply(dialin + '4', True, False, False, False)
            self.assertFalse(calls)
            self.updater.apply(dialin, True, False, False, False)
            self.assertEqual(1, len(calls))
            self.assertIn(dialin, calls[0])

    def test_apply_refuses_unavailable_or_ambiguous_reboot_detection_before_flashing(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()), \
                patch('builtins.input', side_effect=AssertionError('prompted')), contextlib.redirect_stdout(io.StringIO()):
            self.prepared_root(directory)
            for ports in ([], [PORT, PORT + '2'], [PORT + '2'], ValueError('no detection')):
                with self.subTest(ports=ports), patch.object(self.updater, 'detect_ports', side_effect=[ports]), \
                        self.assertRaisesRegex(ValueError, 'apply requires'):
                    self.updater.apply(PORT, False, False, False, False)

    def test_apply_never_updates_bwm_after_failed_verify_or_when_current(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepared_root(directory)
            calls = []
            def run(*args, **kwargs):
                if args[0] == 'git':
                    return GitOnly()(*args, **kwargs)
                calls.append(args)
            with patch.object(self.updater, 'run', run), patch.object(self.updater, 'detect_ports', return_value=[PORT]), \
                    patch('time.sleep'), contextlib.redirect_stdout(io.StringIO()) as out:
                bad = device_status(os_line='mismatch', bwm_version='V1')
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(bad)), \
                        self.assertRaisesRegex(ValueError, 'does not match'):
                    self.updater.apply(PORT, True, False, False, False)
                self.assertEqual(1, len(calls))
                self.assertIn('--no-bwm', calls[0])
                calls.clear()
                with patch.object(self.updater, 'load_usb', return_value=usb_returning(device_status(bwm_version='7d75350'))):
                    self.updater.apply(PORT, True, False, True, False)
                self.assertEqual(1, len(calls))
                self.assertIn('--no-fpga', calls[0])
                self.assertIn('BWM already runs 7d75350; not flashed.', out.getvalue())

    def test_apply_dry_run_does_not_prompt_or_open_usb(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(self.updater, 'run', GitOnly()), \
                patch.object(self.updater, 'load_usb', side_effect=AssertionError('USB opened')), \
                patch('builtins.input', side_effect=AssertionError('prompted')), contextlib.redirect_stdout(io.StringIO()) as out, \
                patch('sys.argv', ['update.py', 'apply', '--port', PORT, '--dry-run', '--no-fpga']):
            data = self.prepared_root(directory)
            self.updater.main()
            self.assertIn('--flash --no-bwm --no-fpga --image', out.getvalue())
            self.assertIn('pm5 bwm upgrade', out.getvalue())
            (data / 'state/bwm.json').unlink()
            out.seek(0)
            out.truncate()
            self.updater.main()
            self.assertIn('BWM: skipped (BWM image is not-prepared)', out.getvalue())
            self.assertNotIn('pm5 bwm upgrade', out.getvalue())

    def test_apply_uses_new_port_and_checks_final_bwm(self):
        for final in ('V4-4-g7d75350', 'V1'):
            with self.subTest(final=final), tempfile.TemporaryDirectory() as directory:
                self.prepared_root(directory)
                calls = []
                def run(*args, **kwargs):
                    if args[0] == 'git':
                        return GitOnly()(*args, **kwargs)
                    calls.append(args)
                def query(port):
                    return device_status(bwm_version=final if len(calls) == 2 else 'V1')
                with patch.object(self.updater, 'run', run), patch('builtins.input', return_value='FLASH') as prompt, \
                        patch.object(self.updater, 'load_usb', return_value=SimpleNamespace(query=query)), \
                        patch.object(self.updater, 'detect_ports', side_effect=[[PORT], [], [PORT, PORT+'2'], [PORT+'2'], [PORT+'3']]), \
                        patch('time.sleep'), patch('time.monotonic', side_effect=[0, 0, 1, 2, 3, 3, 64]), \
                        contextlib.redirect_stdout(io.StringIO()) as out:
                    if final == 'V1':
                        with self.assertRaisesRegex(ValueError, 'BWM reports V1; expected V4'):
                            self.updater.apply(PORT, False, False, False, False)
                    else:
                        self.updater.apply(PORT, False, False, False, False)
                        self.assertIn('PASS bwm-version', out.getvalue())
                    prompt.assert_called_once()
                    self.assertEqual(2, len(calls))
                    self.assertIn(PORT+'2', calls[1])
                    self.assertIn('pm5 bwm upgrade', calls[1][-1])
        with self.assertRaisesRegex(ValueError, 'No PM5 answered'):
            self.updater.wait_for_device(timeout=0)

    def test_invalid_login_only_blocks_download(self):
        with patch.object(self.updater, 'gh_login', return_value='invalid'), \
                patch.object(self.updater, 'idf_version', return_value='ESP-IDF v6.1'), \
                patch('shutil.which', return_value='/bin/tool'), patch('sys.argv', ['update.py', 'doctor']), \
                patch.object(self.updater, 'run', side_effect=AssertionError('must not contact CI')), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.updater.main()
            self.assertIn('INVALID — run: gh auth login -h github.com', output.getvalue())
            self.assertIn('ESP-IDF v6.1 — reference build uses v5.5.2', output.getvalue())
            with self.assertRaisesRegex(ValueError, 'not logged in'):
                self.updater.download_bwm()

    def test_doctor_without_optional_tools(self):
        with patch('shutil.which', side_effect=lambda x: None if x in ('gh', 'idf.py') else '/bin/tool'), \
                patch('sys.argv', ['update.py', 'doctor']), contextlib.redirect_stdout(io.StringIO()) as output:
            self.updater.main()
            self.assertIn('gh not installed', output.getvalue())
            self.assertIn('idf.py (build-bwm only): not on PATH', output.getvalue())

    def test_prepare_requires_tools_and_rejects_conflicting_options(self):
        for first, second in (('--base-only', '--local-bwm'), ('--base-only', '--ci-bwm'), ('--local-bwm', '--ci-bwm')):
            with patch('sys.argv', ['update.py', 'prepare', first, second]), \
                    contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                self.updater.main()
            self.assertEqual(2, error.exception.code)
        with patch('sys.argv', ['update.py', 'prepare', '--ci-bwm']), \
                patch.object(self.updater, 'missing_tools', return_value=['gh']) as tools, \
                patch.object(self.updater, 'fetch', side_effect=AssertionError('must not fetch')), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ValueError, '^Install missing tools using the README before preparing firmware.$'):
                self.updater.main()
        tools.assert_called_once_with(require_gh=True, require_idf=False)
        expectations = {'--local-bwm': (False, True, 'build_bwm'), '--base-only': (False, False, None),
                        '--ci-bwm': (True, False, 'download_bwm'), '': (False, False, 'bundled_bwm')}
        for option, (require_gh, require_idf, obtain) in expectations.items():
            with self.subTest(option=option), patch('sys.argv', ['update.py', 'prepare'] + ([option] if option else [])), \
                    patch.object(self.updater, 'missing_tools', return_value=[]) as tools, \
                    patch.object(self.updater, 'fetch') as fetch, patch.object(self.updater, 'build_pm5') as build, \
                    patch.object(self.updater, 'build_bwm') as local, patch.object(self.updater, 'download_bwm') as download, \
                    patch.object(self.updater, 'bundled_bwm') as bundled, \
                    patch.object(self.updater, 'print_status') as show, contextlib.redirect_stdout(io.StringIO()):
                self.updater.main()
            tools.assert_called_once_with(require_gh=require_gh, require_idf=require_idf)
            fetch.assert_called_once_with()
            build.assert_called_once_with(bool(option == '--base-only'), build.call_args.args[1])
            self.assertEqual(obtain == 'build_bwm', local.called)
            self.assertEqual(obtain == 'download_bwm', download.called)
            self.assertEqual(obtain == 'bundled_bwm', bundled.called)
            show.assert_called_once_with()


if __name__ == '__main__':
    unittest.main()
