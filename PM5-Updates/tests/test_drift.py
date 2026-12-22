import contextlib
import datetime
import hashlib
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'update.py'
REPOSITORY = 'fixtures/pm5'
ORIGIN = f'https://github.com/{REPOSITORY}.git'
REVIEW_DATE = '2020-01-01'
APP_REVIEWED_OS = ['012345678', 'abcdef012']
REVIEWED_FILES = {
    'changed.txt': b'old line\nshared line\n',
    'unchanged.bin': b'\x00\xff\r\n',
    'removed.txt': b'removed line\n',
}
HEAD_FILES = {
    'changed.txt': b'new line\nshared line\nadded line\n',
    'unchanged.bin': REVIEWED_FILES['unchanged.bin'],
}


class DriftTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location('updater', SCRIPT)
        self.updater = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.updater)

        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        root = pathlib.Path(stack.enter_context(tempfile.TemporaryDirectory()))
        # Ignore inherited repository/index overrides and prohibit nonlocal transports.
        git_env = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
        git_env.update(GIT_ALLOW_PROTOCOL='file', GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1')
        stack.enter_context(patch.dict(os.environ, git_env, clear=True))
        self.remote = root / 'remote'
        self.checkout = root / 'cache' / 'sources' / 'pm5'
        self.manifest = root / 'upstream.json'
        stack.enter_context(patch.object(self.updater, 'DATA', root / 'cache'))
        stack.enter_context(patch.object(self.updater, 'UPSTREAM', self.manifest, create=True))
        stack.enter_context(patch.object(self.updater, 'REPOS', {'pm5': REPOSITORY}))

        self.remote.mkdir()
        self.git(self.remote, 'init', '--quiet', '--initial-branch=master')
        self.git(self.remote, 'config', '--local', 'user.name', 'Drift Test')
        self.git(self.remote, 'config', '--local', 'user.email', 'drift@example.invalid')
        self.reviewed = self.commit_files(REVIEWED_FILES)
        (self.remote / 'removed.txt').unlink()
        self.head = self.commit_files(HEAD_FILES)
        self.write_manifest(REVIEWED_FILES)

        # Redirect only transport commands; origin checks and all Git work stay real.
        run = self.updater.run

        def local_run(*args, **kwargs):
            if args[:2] in (('git', 'clone'), ('git', 'fetch')):
                args = ('git', '-c', f'url.{self.remote.as_uri()}.insteadOf={ORIGIN}', *args[1:])
            return run(*args, **kwargs)

        stack.enter_context(patch.object(self.updater, 'run', local_run))

    @staticmethod
    def git(cwd, *args):
        return subprocess.run(['git', *args], cwd=cwd, check=True, text=True,
                              stdout=subprocess.PIPE).stdout.strip()

    def commit_files(self, files):
        for path, contents in files.items():
            (self.remote / path).write_bytes(contents)
        self.git(self.remote, 'add', '--all')
        self.git(self.remote, 'commit', '--quiet', '-m', 'Fixture revision')
        return self.git(self.remote, 'rev-parse', 'HEAD')

    def clone_checkout(self):
        self.checkout.parent.mkdir(parents=True)
        self.git(self.checkout.parent, 'clone', '--quiet', self.remote.as_uri(), str(self.checkout))
        self.git(self.checkout, 'remote', 'set-url', 'origin', ORIGIN)

    def write_manifest(self, paths):
        self.manifest.write_text(json.dumps({
            'reviewed': REVIEW_DATE,
            'app_reviewed_os': APP_REVIEWED_OS,
            'pm5': {
                'repository': REPOSITORY,
                'commit': self.reviewed,
                'scope': 'Local drift test fixture.',
                'sources': [{'path': path, 'sha256': '', 'size_bytes': 0} for path in paths],
            },
        }))

    def cli(self, *args, error=None):
        stdout = io.StringIO()
        with patch.object(sys, 'argv', [str(SCRIPT), *args]), contextlib.redirect_stdout(stdout):
            if error is None:
                self.updater.main()
            else:
                with self.assertRaisesRegex(ValueError, error):
                    self.updater.main()
        return stdout.getvalue()

    def test_drift_refuses_unfetched_sources(self):
        for flags in ((), ('--json',), ('--remote',)):
            with self.subTest(flags=flags):
                self.cli('drift', *flags, error=r'^pm5 sources are missing\. Run \./update\.py fetch first\.$')

    def assert_manifest_hashes(self, manifest, files):
        self.assertEqual(
            {entry['path']: (entry['sha256'], entry['size_bytes']) for entry in manifest['pm5']['sources']},
            {path: (hashlib.sha256(contents).hexdigest(), len(contents)) for path, contents in files.items()},
        )

    def test_drift_reports_changed_unchanged_and_removed_paths(self):
        self.clone_checkout()
        output = self.cli('drift', error='Audited upstream files changed')
        self.assertIn(f'pm5: reviewed {self.reviewed[:9]} ({REVIEW_DATE}), '
                      f'checkout {self.head[:9]}, 1 commits ahead', output)
        self.assertRegex(output, r'(?m)^\s*changed +changed\.txt \(\+2 -1\)$')
        self.assertRegex(output, r'(?m)^\s*unchanged +unchanged\.bin$')
        self.assertRegex(output, r'(?m)^\s*missing +removed\.txt$')

    def test_drift_json_reports_drift_even_when_command_fails(self):
        self.clone_checkout()
        report = json.loads(self.cli('drift', '--json', error='Audited upstream files changed'))
        self.assertEqual(set(report), {'pm5'})
        pm5 = report['pm5']
        self.assertEqual((pm5['reviewed_commit'], pm5['head'], pm5['commits_ahead']),
                         (self.reviewed, self.head, 1))
        files = {entry['path']: entry for entry in pm5['files']}
        self.assertEqual({path: entry['state'] for path, entry in files.items()}, {
            'changed.txt': 'changed', 'unchanged.bin': 'unchanged', 'removed.txt': 'missing',
        })
        self.assertEqual((files['changed.txt']['added'], files['changed.txt']['deleted']), (2, 1))

    def test_rehash_reads_reviewed_git_objects_instead_of_head(self):
        self.clone_checkout()
        self.cli('drift', '--rehash')
        manifest = json.loads(self.manifest.read_text())
        self.assertEqual(manifest['pm5']['commit'], self.reviewed)
        self.assertEqual(manifest['reviewed'], REVIEW_DATE)
        self.assert_manifest_hashes(manifest, REVIEWED_FILES)

    def test_record_updates_the_baseline_without_approving_a_new_app_build(self):
        self.clone_checkout()
        self.write_manifest(HEAD_FILES)
        before = datetime.date.today().isoformat()
        self.cli('drift', '--record')
        manifest = json.loads(self.manifest.read_text())
        self.assertEqual(manifest['pm5']['commit'], self.head)
        self.assertIn(manifest['reviewed'], {before, datetime.date.today().isoformat()})
        self.assertEqual(manifest['app_reviewed_os'], APP_REVIEWED_OS)
        self.assert_manifest_hashes(manifest, HEAD_FILES)
        report = json.loads(self.cli('drift', '--json'))['pm5']
        self.assertEqual(report['commits_ahead'], 0)
        self.assertEqual({item['path']: item['state'] for item in report['files']},
                         {path: 'unchanged' for path in HEAD_FILES})

    def test_drift_and_record_refuse_older_or_divergent_checkout_without_changing_pins(self):
        self.clone_checkout()
        self.write_manifest(HEAD_FILES)
        self.cli('drift', '--record')
        original = self.manifest.read_bytes()
        self.git(self.checkout, 'switch', '--quiet', '--detach', self.reviewed)
        for relation in ('behind', 'diverged'):
            if relation == 'diverged':
                self.git(self.checkout, '-c', 'user.name=Drift Test', '-c', 'user.email=drift@example.invalid',
                         'commit', '--quiet', '--allow-empty', '-m', 'Other branch')
            for options in ((), ('--record',)):
                with self.subTest(relation=relation, options=options):
                    self.cli('drift', *options, error=relation)
                    self.assertEqual(self.manifest.read_bytes(), original)

    def test_missing_object_leaves_manifest_unchanged(self):
        self.clone_checkout()
        for option, paths, missing in (
            ('--rehash', (*HEAD_FILES, 'never-tracked.txt'), 'never-tracked.txt'),
            ('--record', REVIEWED_FILES, 'removed.txt'),
        ):
            with self.subTest(option=option):
                self.write_manifest(paths)
                original = self.manifest.read_bytes()
                self.cli('drift', option, error=missing.replace('.', r'\.'))
                self.assertEqual(self.manifest.read_bytes(), original)

    def test_fetch_reviewed_refuses_to_move_existing_checkout_backwards(self):
        self.clone_checkout()
        self.cli('fetch', '--reviewed', error='past the reviewed commit')
        self.assertEqual(self.git(self.checkout, 'rev-parse', 'HEAD'), self.head)
        self.assertEqual(self.git(self.checkout, 'branch', '--show-current'), 'master')

    def test_fresh_reviewed_clone_stops_at_pin_and_plain_fetch_fast_forwards(self):
        self.cli('fetch', '--reviewed')
        self.assertEqual(self.git(self.checkout, 'rev-parse', 'HEAD'), self.reviewed)
        self.assertEqual(self.git(self.checkout, 'branch', '--show-current'), 'master')
        self.cli('fetch')
        self.assertEqual(self.git(self.checkout, 'rev-parse', 'HEAD'), self.head)

    def test_interrupted_first_fetch_does_not_block_the_next_one(self):
        run = self.updater.run

        def interrupted(*args, **kwargs):
            if args[:2] == ('git', 'checkout'):
                raise KeyboardInterrupt
            return run(*args, **kwargs)

        with patch.object(self.updater, 'run', interrupted), self.assertRaises(KeyboardInterrupt):
            self.cli('fetch', '--reviewed')
        self.assertFalse(self.checkout.exists())
        self.cli('fetch', '--reviewed')
        self.assertEqual(self.git(self.checkout, 'rev-parse', 'HEAD'), self.reviewed)


if __name__ == '__main__':
    unittest.main()
