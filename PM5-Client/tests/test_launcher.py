import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'pm5'

class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(SCRIPT.exists(), 'Local client launcher has not been implemented')
        from importlib.machinery import SourceFileLoader
        loader = SourceFileLoader('launcher', str(SCRIPT))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        self.launcher = importlib.util.module_from_spec(spec)
        loader.exec_module(self.launcher)
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.launcher.CLIENT = Path(self.directory.name) / 'proxmark3'
        self.launcher.CLIENT.write_text('#!/bin/sh\nexit 0\n')
        self.launcher.CLIENT.chmod(0o755)

    def test_default_run_uses_auto_detected_port_and_local_working_directory(self):
        with patch.object(self.launcher.updater, 'resolve_port', return_value='/dev/cu.usbmodem123'), \
                patch.object(self.launcher.subprocess, 'run') as run:
            run.return_value.returncode = 0
            self.assertEqual(0, self.launcher.main([]))
            args, kwargs = run.call_args
            self.assertEqual([str(self.launcher.CLIENT), '--port', '/dev/cu.usbmodem123'], args[0])
            self.assertEqual(self.launcher.ROOT, kwargs['cwd'])

    def test_offline_does_not_detect_or_open_a_serial_port(self):
        with patch.object(self.launcher.updater, 'resolve_port', side_effect=AssertionError('must stay offline')), \
                patch.object(self.launcher.subprocess, 'run') as run:
            run.return_value.returncode = 7
            self.assertEqual(7, self.launcher.main(['--offline', '--incognito', '-c', 'help']))
            self.assertEqual([str(self.launcher.CLIENT), '--incognito', '-c', 'help'], run.call_args.args[0])

    def test_missing_binary_explains_build_command(self):
        self.launcher.CLIENT.unlink()
        with self.assertRaisesRegex(ValueError, '--build'):
            self.launcher.main(['--offline'])

    def test_offline_with_explicit_port_is_rejected(self):
        with self.assertRaises(SystemExit) as error:
            self.launcher.main(['--offline', '--port', '/dev/cu.usbmodem123'])
        self.assertEqual(2, error.exception.code)

if __name__ == '__main__':
    unittest.main()
