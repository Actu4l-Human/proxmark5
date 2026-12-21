import importlib.util
import pathlib
import socket
import struct
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'pm5usb.py'
spec = importlib.util.spec_from_file_location('pm5usb', SCRIPT)
pm5usb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pm5usb)
crc_a, request = pm5usb.crc_a, pm5usb.request

CAPABILITIES_V13 = bytes.fromhex('0d000000000432060086ffbf3ce00f002006')
VERSION_TEXT = (
    ' [ \x1b[33mARM\x1b[0m ]\n'
    '  Bootrom.... Iceman/master/v4.23346-675-g0bf02faa4-suspect 2026-11-15 20:34:08 214e6c1d7\n'
    '  OS......... Iceman/master/v4.23346-1152-g85287c5ae-suspect 2026-11-28 10:00:00 0c475ac55\n'
    '  Compiler... GCC 12.3.1\n'
)


def reply(command, payload=b'', status=0, reason=0):
    frame = b'PM3b' + struct.pack('<HbbH', 0x8000 | len(payload), status, reason, command) + payload
    return frame + struct.pack('>H', crc_a(frame))


class VersionTextTests(unittest.TestCase):
    def test_declared_version_excludes_optional_flash_size(self):
        payload = struct.pack('<III', 1, 2, 4) + b'PM5\0'
        self.assertEqual(pm5usb.decode_version_text(payload), 'PM5')
        self.assertEqual(pm5usb.decode_version_text(payload + b'\xff\x80\x10\x00'), 'PM5')

    def test_stops_at_first_nul_and_replaces_invalid_utf8(self):
        payload = struct.pack('<III', 1, 2, 7) + b'PM\xff\0old'
        self.assertEqual(pm5usb.decode_version_text(payload), 'PM\ufffd')

    def test_rejects_invalid_declared_lengths(self):
        for payload in (b'\0' * 11, struct.pack('<III', 1, 2, 0) + b'PM5\0',
                        struct.pack('<III', 1, 2, 5) + b'PM5\0'):
            with self.subTest(payload=payload), self.assertRaises(ValueError):
                pm5usb.decode_version_text(payload)


class VersionLineTests(unittest.TestCase):
    def test_os_and_bootrom_lines_ignore_ansi_and_other_lines(self):
        self.assertEqual('Iceman/master/v4.23346-1152-g85287c5ae-suspect 2026-11-28 10:00:00 0c475ac55',
                         pm5usb.os_line(VERSION_TEXT))
        self.assertEqual('Iceman/master/v4.23346-675-g0bf02faa4-suspect 2026-11-15 20:34:08 214e6c1d7',
                         pm5usb.bootrom_line(VERSION_TEXT))

    def test_missing_or_repeated_lines_are_ambiguous(self):
        for text in ('', '  Bootrom.... only\n', '  OS......... one\n  OS......... two\n'):
            with self.subTest(text=text):
                self.assertIsNone(pm5usb.os_line(text))
        self.assertIsNone(pm5usb.bootrom_line(VERSION_TEXT + '  Bootrom.... again\n'))


class CapabilitiesTests(unittest.TestCase):
    def test_v13_layout_decodes_the_pm5_flags(self):
        capabilities = pm5usb.decode_capabilities(CAPABILITIES_V13)
        for flag in ('is_pm5', 'has_bwm', 'has_hf_a', 'has_iso15693', 'has_lf'):
            self.assertIs(True, capabilities[flag], flag)
        self.assertEqual(4064, capabilities['maximum_payload'])

    def test_other_lengths_and_versions_are_not_decoded(self):
        self.assertIsNone(pm5usb.decode_capabilities(CAPABILITIES_V13[:17]))
        self.assertIsNone(pm5usb.decode_capabilities(b'\x0c' + CAPABILITIES_V13[1:]))
        self.assertIsNone(pm5usb.decode_capabilities(b''))


class BatteryTests(unittest.TestCase):
    def test_packed_reply_round_trips(self):
        payload = struct.pack('<??HHhHHHhBBB', True, True, 87, 4123, -150, 1200, 1500, 1500, 254, 0, 2, 100)
        battery = pm5usb.decode_battery(payload)
        self.assertEqual({'present': True, 'gauge_ok': True, 'charge_percent': 87, 'voltage_mv': 4123,
                          'current_ma': -150, 'remaining_mah': 1200, 'full_charge_mah': 1500,
                          'design_capacity_mah': 1500, 'temperature_c': 25.4, 'charger_fault': 0,
                          'charge_status': 2, 'health_percent': 100}, battery)

    def test_other_lengths_are_rejected(self):
        payload = struct.pack('<??HHhHHHhBBB', False, False, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        for size in (18, 20):
            with self.subTest(size=size), self.assertRaises(ValueError):
                pm5usb.decode_battery((payload + b'\0')[:size])


class RequestTests(unittest.TestCase):
    def setUp(self):
        self.local, self.peer = socket.socketpair()
        self.addCleanup(self.local.close)
        self.addCleanup(self.peer.close)

    def test_returns_the_payload_and_skips_frames_for_other_commands(self):
        payload = struct.pack('<III', 1, 2, 4) + b'PM5\0'
        self.peer.sendall(reply(0x0500, b'debug output') + reply(0x0107, payload))
        self.assertEqual(payload, request(self.local.fileno(), 0x0107))

    def test_wrong_checksum_is_rejected(self):
        corrupted = bytearray(reply(0x0107, b'ok'))
        corrupted[-1] ^= 0xFF
        self.peer.sendall(bytes(corrupted))
        with self.assertRaisesRegex(ValueError, 'checksum'):
            request(self.local.fileno(), 0x0107)

    def test_nonzero_status_raises_device_status_error(self):
        self.peer.sendall(reply(0x0184, status=1, reason=2))
        with self.assertRaises(pm5usb.DeviceStatusError) as error:
            request(self.local.fileno(), 0x0184)
        self.assertEqual((0x0184, 1, 2),
                         (error.exception.command, error.exception.status, error.exception.reason))
        self.assertEqual('Command 0184: status=1, reason=2', str(error.exception))


if __name__ == '__main__':
    unittest.main()
